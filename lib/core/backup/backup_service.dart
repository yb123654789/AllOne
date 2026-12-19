import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart' hide ZLibDecoder;
import 'package:path/path.dart' as p;

import '../storage/app_paths.dart';
import '../storage/data_tree.dart';
import '../storage/space.dart';
import '../storage/vault.dart';

import 'package:uuid/uuid.dart';

import '../storage/atomic_file.dart';

/// 备份选项：用于减小备份体积。
class BackupOptions {
  /// 排除「回收站」内容（待办里 status 为 done / archived 的顶层条目及其附件）
  final bool excludeTrash;

  /// 只备份该时间之后修改过的**附件**（null = 全部）；
  /// JSON 元数据始终完整备份，避免备份出来恢复不回完整结构。
  final DateTime? mediaModifiedAfter;

  const BackupOptions({this.excludeTrash = false, this.mediaModifiedAfter});

  static const none = BackupOptions();
}

/// 备份 / 恢复服务。
///
/// 设计：默认推荐 U 盘手动备份 —— 一键把整个 AllOneData 打包成 zip，
/// 复制到 U 盘或外部目录即完成备份；恢复时选择 zip 导入覆盖。
///
/// **内存策略**：数据里可能有很大的附件（实测有单段 500 MB 以上的录音），
/// 因此导出与恢复都采用**流式**读写，而不是把整个文件 / 整个 zip 读进内存：
/// 导出用 `ZipFileEncoder.addFile`（内部走 `InputFileStream`），
/// 恢复按块读取压缩数据并校验解压结果。
class BackupService {
  BackupService._();

  /// 判断某文件是否为「原子写入留下的临时文件」。
  ///
  /// 必须精确判断：早期实现用的是 `path.endsWith('.tmp')`，
  /// 那会**误伤用户自己的附件** —— 只要有人的文件名正好以 `.tmp` 结尾，
  /// 它就会被静默排除在备份之外（数据丢了都不知道）。
  static bool isBackupTempArtifact(String path) {
    final name = p.posix.basename(path.replaceAll('\\', '/'));
    // 原子写入产物：<真实文件名>.tmp（如 xxx.json.tmp / media.jpg.tmp）
    if (name.endsWith('.tmp')) {
      final base = name.substring(0, name.length - 4);
      // 仅当去掉 .tmp 后看起来是个真实文件（含扩展名）才认定是临时文件
      return p.extension(base).isNotEmpty;
    }
    return false;
  }

  /// 从附件文件名里解析创建时间（形如 `1787658907441_xxx.jpg`）。
  ///
  /// 拿不到就返回 null（视为「无法判断时间」，一律保留）。
  static DateTime? mediaDateFromName(String path) {
    final name = p.posix.basenameWithoutExtension(path.replaceAll('\\', '/'));
    final us = name.indexOf('_');
    final head = us > 0 ? name.substring(0, us) : name;
    final ms = int.tryParse(head);
    if (ms == null || ms <= 0) return null;
    // 毫秒时间戳的合理范围：2001-09-09 ~ 2096 年
    if (ms < 1000000000000 || ms > 4000000000000) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// 读取待办数据，算出「回收站条目」的 id 集合（用于排除）。
  static Future<Set<String>> _trashTodoIds(Directory root) async {
    final dir = Directory(p.join(root.path, 'todo', 'items'));
    final ids = <String>{};
    if (!await dir.exists()) return ids;
    await for (final e in dir.list()) {
      if (e is! File || !e.path.endsWith('.json')) continue;
      try {
        final decoded = jsonDecode(await Vault.readText(e));
        if (decoded is! Map) continue;
        final status = decoded['status'];
        if (status == 'done' || status == 'archived') {
          ids.add(p.basenameWithoutExtension(e.path));
        }
      } catch (_) {
        // 单文件损坏不影响整体：保留该文件
      }
    }
    return ids;
  }

  /// 导出完整备份 zip，返回 zip 文件路径。
  ///
  /// 逐文件流式写入，单个附件的体积不影响内存占用。
  static Future<String> exportBackup({
    BackupOptions options = BackupOptions.none,
    Directory? source,
    File? output,
    bool Function(String)? include,
  }) async {
    final root = source ?? await AppPaths.dataRoot();
    final ts = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${ts.year}${two(ts.month)}${two(ts.day)}_${two(ts.hour)}${two(ts.minute)}';
    final zipPath =
        output?.path ??
        p.join(
          root.parent.path,
          'AllOne_backup_${stamp}_${const Uuid().v4()}.zip',
        );

    // 需要排除的回收站条目 id（用于跳过其 JSON 与整个附件目录）
    final trashIds = options.excludeTrash
        ? await _trashTodoIds(root)
        : const <String>{};

    final start = DataTree.revision;
    await writeAtomic(File(zipPath), (tmp) async {
      final encoder = ZipFileEncoder();
      encoder.create(tmp.path);
      try {
        await for (final entity in root.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          if (isBackupTempArtifact(entity.path)) continue;
          if (p.basename(entity.path) == '.schema') continue;
          final rel = p
              .relative(entity.path, from: root.path)
              .replaceAll('\\', '/');

          if (include == null ? rel.startsWith('.sync/') : !include(rel)) {
            continue;
          }
          // 1) 排除回收站条目（JSON 文件 + 同 id 的附件目录）
          if (trashIds.isNotEmpty && _isUnderTrashItem(rel, trashIds)) {
            continue;
          }

          // 2) 按时间排除旧附件
          final cutoff = options.mediaModifiedAfter;
          if (cutoff != null && _isMediaPath(rel)) {
            final d = mediaDateFromName(rel);
            // 解析不出时间的一律保留，宁可备份大一点也不要漏数据
            if (d != null && d.isBefore(cutoff)) continue;
          }

          // addFile 内部使用 InputFileStream 分块读取，不会把文件整体读入内存
          await encoder.addFile(entity, rel);
        }
      } finally {
        await encoder.close();
      }
      if (start != DataTree.revision) throw StateError('数据正在变化，请重新备份');
    });
    return zipPath;
  }

  /// 该相对路径是否属于回收站条目（`todo/items/<id>.json` 或 `todo/items/<id>/...`）
  static bool _isUnderTrashItem(String rel, Set<String> trashIds) {
    const prefix = 'todo/items/';
    if (!rel.startsWith(prefix)) return false;
    final rest = rel.substring(prefix.length);
    final slash = rest.indexOf('/');
    final id = slash < 0
        ? p.basenameWithoutExtension(rest)
        : rest.substring(0, slash);
    return trashIds.contains(id);
  }

  /// 是否为附件文件（位于某条目目录的 media/ 下）
  static bool _isMediaPath(String rel) => rel.contains('/media/');

  /// 整份解压到同盘副本，全部成功后才切换。增量包中未包含的附件继续保留。
  static Future<void> restoreFromZip(
    String zipPath, {
    Directory? destination,
    String? password,
  }) async {
    final root = destination ?? await AppPaths.dataRoot();
    final inbox = await root.parent.createTemp('.allone-import-');
    try {
      await unpack(zipPath, inbox);
      if (await Directory(p.join(inbox.path, '.sync')).exists()) {
        throw const FormatException('请从「双端同步」导入同步包');
      }
      final encrypted = File(p.join(inbox.path, Vault.marker));
      final from = await encrypted.exists()
          ? await Vault.unlock(inbox, password ?? '')
          : null;
      final to = Vault.home?.path == root.path ? Vault.current : null;
      await Space.check(root, await Space.size(root) + await Space.size(inbox));
      await DataTree(root).change((stage) async {
        await for (final f in inbox.list(recursive: true, followLinks: false)) {
          if (f is! File) continue;
          final name = Vault.relative(f, inbox);
          if (name == Vault.marker) continue;
          final out = File(p.join(stage.path, name));
          await transfer(f, out, name, from, to);
        }
      });
    } finally {
      await inbox.delete(recursive: true);
    }
  }

  static Future<void> transfer(
    File f,
    File out,
    String name,
    Vault? from,
    Vault? to,
  ) async {
    final protect = Vault.protected(name);
    Stream<List<int>> contents() =>
        from != null && protect ? from.open(f, name) : f.openRead();
    if (name.endsWith('.json') && !name.contains('/media/')) {
      final decoded = jsonDecode(
        await contents().transform(utf8.decoder).join(),
      );
      if (decoded is! Map && decoded is! List) {
        throw const FormatException('备份中含无效记录');
      }
    }
    await writeAtomic(out, (tmp) async {
      if (to != null && protect) {
        await to.seal(contents(), tmp, name);
      } else {
        await contents().pipe(tmp.openWrite());
      }
    });
  }

  static Future<void> unpack(String zipPath, Directory stage) async {
    final input = InputFileStream(zipPath);
    try {
      final archive = ZipDecoder().decodeBuffer(input);
      final expected = archive.fold<int>(0, (sum, file) => sum + file.size);
      await Space.check(stage, expected);
      final seen = <String>{};
      for (final file in archive) {
        if (file.isSymbolicLink) throw const FormatException('备份不得含链接');
        if (!file.isFile) continue;
        final rel = DataTree.safeName(file.name);
        if (rel == '.schema' || !seen.add(rel.toLowerCase())) {
          throw const FormatException('备份路径冲突');
        }
        final out = File(p.join(stage.path, rel));
        await writeAtomic(out, (tmp) => _extract(file, tmp));
      }
      if (seen.isEmpty) throw const FormatException('备份为空');
    } finally {
      await input.close();
    }
  }

  /// archive 3.x 的 writeContent 会展开整个附件。按块解压常见的
  /// DEFLATE / STORE 文件，边写边核对长度和 CRC，损坏时保留原文件。
  static Future<void> _extract(ArchiveFile file, File tmp) async {
    final raw = file.rawContent;
    if (raw == null) throw const FormatException('备份缺少文件内容');
    Stream<List<int>> chunks() async* {
      while (!raw.isEOS) {
        yield raw.readBytes(64 * 1024).toUint8List();
      }
    }

    final Stream<List<int>> data;
    if (file.compressionType == ArchiveFile.DEFLATE) {
      data = chunks().transform(ZLibDecoder(raw: true));
    } else if (file.compressionType == ArchiveFile.STORE) {
      data = chunks();
    } else {
      // 兼容由其他 ZIP 工具生成、archive 能解码的压缩方法。
      data = Stream.value(file.content as List<int>);
    }

    var crc = 0;
    var size = 0;
    final output = await tmp.open(mode: FileMode.write);
    try {
      await for (final bytes in data) {
        size += bytes.length;
        if (size > file.size) throw const FormatException('备份文件长度异常');
        crc = getCrc32(bytes, crc);
        await output.writeFrom(bytes);
      }
      if (size != file.size || crc != file.crc32) {
        throw FormatException('备份文件校验失败：${file.name}');
      }
      await output.flush();
    } finally {
      await output.close();
    }
  }

  /// 计算数据目录大小（用于展示）。
  static Future<int> dataSizeBytes() async {
    final root = await AppPaths.dataRoot();
    var total = 0;
    await for (final e in root.list(recursive: true, followLinks: false)) {
      if (e is File) {
        total += await e.length();
      }
    }
    return total;
  }
}
