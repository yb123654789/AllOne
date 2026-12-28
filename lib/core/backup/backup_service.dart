import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart' hide ZLibDecoder;
import 'package:path/path.dart' as p;

import '../models/quest_models.dart';
import '../todo/todo_models.dart';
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

  // 媒体目录允许多扩展名附件，仅排除原子写入生成的 UUID 临时文件。
  static final _temporary = RegExp(
    r'^allone\.[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.tmp$',
  );
  static bool isBackupTempArtifact(String path) {
    final normalized = path.replaceAll('\\', '/');
    return _temporary.hasMatch(p.posix.basename(normalized)) ||
        (!normalized.split('/').contains('media') && normalized.endsWith('.json.tmp'));
  }

  /// 从附件文件名里解析创建时间（形如 `1787658907441_xxx.jpg`）。
  ///
  /// 拿不到就返回 null（视为「无法判断时间」，一律保留）。
  static DateTime? mediaDateFromName(String path) {
    final name = p.posix.basenameWithoutExtension(path.replaceAll('\\', '/'));
    final match = RegExp(r'^(\d{13})(?:_.*|-\d+)?$').firstMatch(name);
    if (match == null) return null;
    final ms = int.tryParse(match[1]!);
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
          final rel = p
              .relative(entity.path, from: root.path)
              .replaceAll('\\', '/');

          if (rel == '.schema') continue;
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
    final expected = DataTree.revision;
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
      if (to == null && await Vault.isEncrypted(root)) {
        throw const FormatException('请先解锁本地数据');
      }
      final currentSize = await Space.size(root);
      await Space.check(root, 2 * currentSize + await Space.size(inbox));
      await DataTree(root).change((stage) async {
        if (expected != DataTree.revision) throw StateError('导入期间数据已更改，请重试');
        var count = 0;
        await for (final f in inbox.list(recursive: true, followLinks: false)) {
          if (f is! File) continue;
          final name = Vault.relative(f, inbox);
          if (name == Vault.marker || isBackupTempArtifact(name)) continue;
          count++;
          final out = File(p.join(stage.path, name));
          await transfer(f, out, name, from, to);
        }
        if (count == 0) throw const FormatException('备份中没有可恢复的数据');
      }, saveOriginal: true);
    } finally {
      await inbox.delete(recursive: true);
    }
  }

  /// 校验存储格式，保留旧版允许缺省的可选字段。附件不按记录解析。
  static void validateRecord(String name, Object? data) {
    Never invalid() => throw const FormatException('备份记录与存储格式不符，已保留原数据');
    bool rows(Object? value) => value is List && value.every((row) => row is Map);
    final dir = p.posix.dirname(name);
    final id = p.posix.basenameWithoutExtension(name);
    if (dir == 'habit/logs' || dir == 'quest/logs') {
      if (!rows(data)) invalid();
      return;
    }
    if (data is! Map<String, dynamic>) invalid();
    const records = {
      'diary/entries', 'diary/templates', 'notes/groups', 'notes/topics',
      'habit/habits', 'todo/items', 'todo/templates', 'quest/quests',
      'schedule/terms', 'schedule/courses', 'ledger/accounts',
    };
    if (records.contains(dir) || RegExp(r'^notes/topics/[^/]+/entries$').hasMatch(dir)) {
      if (id.isEmpty || data['id'] != id) invalid();
      for (final field in ['title', 'plainText', 'createdAt', 'updatedAt']) {
        if (data[field] != null && data[field] is! String) invalid();
      }
      final media = data['media'];
      if (media != null) {
        if (!rows(media)) invalid();
        for (final row in media as List) {
          for (final field in ['file', 'external', 'note']) {
            if (row[field] != null && row[field] is! String) invalid();
          }
          if (row['size'] != null && row['size'] is! num) invalid();
        }
      }
      if (data['tags'] != null && data['tags'] is! List) invalid();
      if (data['pinned'] != null && data['pinned'] is! bool) invalid();
      // 在替换数据目录前按实际模型解码，额外检查会被容错解析静默过滤的元素。
      if (dir == 'quest/quests' || dir == 'todo/items') {
        void strings(Object? list) {
          if (list != null && (list is! List || list.any((v) => v is! String))) invalid();
        }
        try {
          if (dir == 'quest/quests') {
            strings(data['todoIds']);
            Quest.fromJson(data);
          } else {
            final pending = [data];
            while (pending.isNotEmpty) {
              final row = pending.removeLast();
              strings(row['tags']);
              final children = row['children'];
              if (children == null) continue;
              if (children is! List) invalid();
              for (final child in children) {
                if (child is! Map<String, dynamic> || child['id'] is! String ||
                    (child['id'] as String).isEmpty) {
                  invalid();
                }
                pending.add(child);
              }
            }
            TodoItem.fromJson(data);
          }
        } on TypeError {
          invalid();
        } on ArgumentError {
          invalid();
        } on StackOverflowError {
          invalid();
        }
      }
      if (dir == 'diary/entries') {
        for (final field in ['timeStamp','locationStamp']) {
          if (data[field] != null && data[field] is! Map) invalid();
        }
        final time = data['timeStamp'], location = data['locationStamp'];
        if (time != null) {
          if (time['enabled'] != null && time['enabled'] is! bool) invalid();
          if (time['pinTop'] != null && time['pinTop'] is! bool) invalid();
          if (time['nodeDate'] != null && time['nodeDate'] is! String) invalid();
        }
        if (location != null) {
          if (location['enabled'] != null && location['enabled'] is! bool) invalid();
          if (location['name'] != null && location['name'] is! String) invalid();
          for (final field in ['lat', 'lng']) {
            if (location[field] != null && location[field] is! num) invalid();
          }
        }
        if (data['templateId'] != null && data['templateId'] is! String) invalid();
      }
    } else if (name == 'calendar/special_days.json') {
      final items = data['specialDays'];
      if (!rows(items)) invalid();
      final ids = <String>{};
      for (final row in items as List) {
        final key = row['id'], date = row['date'];
        if (key is! String || key.isEmpty || !ids.add(key) ||
            date is! String || DateTime.tryParse(date) == null) {
          invalid();
        }
        for (final field in ['archived', 'repeatYearly']) {
          if (row[field] != null && row[field] is! bool) invalid();
        }
        for (final field in ['name','color','type','originDate','archivedAt']) {
          if (row[field] != null && row[field] is! String) invalid();
        }
      }
    } else if (name == 'schedule/sections.json') {
      if (!rows(data['sections'])) invalid();
    } else if (dir == 'ledger/transactions') {
      final account = data['accountId'], month = data['month'];
      if (account is! String || month is! String || '${account}_$month' != id ||
          !rows(data['records'])) {
        invalid();
      }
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
    if (name.toLowerCase().endsWith('.json') && !name.contains('/media/')) {
      // Windows 不能让大小写不同的路径绕过记录校验并覆盖同名文件。
      final parts = name.split('/');
      if ((parts.length > 1 && parts.first != parts.first.toLowerCase()) ||
          (parts.length > 2 && parts[1] != parts[1].toLowerCase()) ||
          (parts.length > 4 && parts[0] == 'notes' && parts[3] != 'entries') ||
          (name.toLowerCase() == 'calendar/special_days.json' &&
              name != 'calendar/special_days.json') ||
          !name.endsWith('.json')) {
        throw const FormatException('记录路径大小写不符');
      }
      final decoded = jsonDecode(
        await contents().transform(utf8.decoder).join(),
      );
      validateRecord(name, decoded);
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
      final length = input.length;
      final decoder = ZipDecoder();
      final archive = decoder.decodeBuffer(input);
      // archive 会合并同名项。先核对原始目录和文件尾，避免静默选中最后一项。
      final directory = decoder.directory;
      final end = directory.filePosition;
      if (end < 0 || end + 22 > length ||
          end + 22 + input.subset(end + 20, 2).readUint16() != length ||
          directory.totalCentralDirectoryEntries != directory.fileHeaders.length ||
          directory.fileHeaders.length != archive.length) {
        throw const FormatException('备份目录不完整或有重复文件');
      }
      final expected = archive.fold<int>(0, (sum, file) => sum + file.size);
      await Space.check(stage, expected);
      final seen = <String>{};
      for (final file in archive) {
        if (file.isSymbolicLink) throw const FormatException('备份不得含链接');
        if (!file.isFile) continue;
        final rel = DataTree.safeName(file.name);
        final key = rel.toLowerCase();
        if (key == '.schema' ||
            (key == Vault.marker && rel != Vault.marker) ||
            (key.startsWith('.sync/') && !rel.startsWith('.sync/')) ||
            !seen.add(key)) {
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
