import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'atomic_file.dart';
import 'edit_queue.dart';
import 'space.dart';

/// 导入、迁移与同步共用同盘暂存区。切换前旧目录完整可用。
class DataTree {
  final Directory root;
  DataTree(this.root);
  Directory get previous => Directory('${root.path}.previous');
  Directory get stage => Directory('${root.path}.staging');
  Directory get recovery => Directory('${root.path}.recovery');
  static const schema = 2;
  static final _queue = EditQueue();
  static int revision = 0;
  // 仅在整个数据目录被替换时改变，独立于普通单文件编辑。
  static int generation = 0;

  static String safeName(String raw) {
    final path = raw.replaceAll('\\', '/');
    final parts = path.split('/');
    if (parts.any(
      (s) =>
          s.isEmpty ||
          s == '.' ||
          s == '..' ||
          s.endsWith(' ') ||
          s.endsWith('.') ||
          s.contains(':') ||
          s.contains('\x00') ||
          RegExp(
            r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
            caseSensitive: false,
          ).hasMatch(s),
    )) {
      throw const FormatException('文件名无效，已停止导入');
    }
    return path;
  }

  static Future<String> hash(File f) async =>
      (await sha256.bind(f.openRead()).first).toString();

  static Future<void> copy(Directory source, Directory target) async {
    await target.create(recursive: true);
    await for (final e in source.list(recursive: true, followLinks: false)) {
      if (e is Link) throw const FormatException('数据目录中存在链接，已停止切换');
      if (e is! File) continue;
      final dest = File(
        p.join(target.path, p.relative(e.path, from: source.path)),
      );
      await dest.parent.create(recursive: true);
      await e.copy(dest.path);
      if (await hash(e) != await hash(dest)) {
        throw const FormatException('数据副本校验未通过');
      }
    }
  }

  /// 首次访问必须先处理上次崩溃遗留的目录，不能抢先创建空目录。
  Future<void> recover() async {
    if (await previous.exists()) {
      if (!await root.exists()) {
        await previous.rename(root.path);
      } else {
        await previous.delete(recursive: true);
      }
    }
    if (await stage.exists()) await stage.delete(recursive: true);
    await root.create(recursive: true);
  }

  Future<void> change(
    Future<void> Function(Directory) apply, {
    bool preserve = true,
    bool saveOriginal = false,
  }) => _queue.run(() async {
    await recover();
    final start = revision;
    try {
      await Space.check(root, await Space.size(root));
      if (preserve) {
        await copy(root, stage);
      } else {
        await stage.create();
      }
      await apply(stage);
      if (start != revision) throw StateError('数据正在变化，请重试');
      // 暂存区通过校验后才拍快照。已持有队列，不能再次排队等待自己。
      if (saveOriginal && !await root.list().isEmpty) {
        await _checkpoint();
      }
      if (start != revision) throw StateError('数据正在变化，请重试');
      await switchWhenIdle(root, () async {
        await root.rename(previous.path);
        try {
          await stage.rename(root.path);
        } catch (_) {
          await previous.rename(root.path);
          rethrow;
        }
      });
      generation++;
      revision++;
      try {
        await previous.delete(recursive: true);
      } on FileSystemException {
        // 新目录已生效，退出后下次启动再次清理。
      }
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  });

  // 旧恢复点单独转换时也使用同一条队列。仅处理能确认属于应用的目录。
  static final _pointName = RegExp(r'^v2-[0-9]{13}-[a-f0-9-]+$');

  Future<List<Directory>> recoveryPoints() => _queue.run(_recoveryPoints);

  Future<List<Directory>> _recoveryPoints() async {
    if (!await recovery.exists()) return <Directory>[];
    final entries = await recovery.list(followLinks: false).toList();
    final names = <String>{};
    for (final entry in entries.whereType<Directory>()) {
      final base = p.basename(entry.path);
      if (_pointName.hasMatch(base)) names.add(base);
      if (base.endsWith('.previous')) {
        final original = p.basenameWithoutExtension(base);
        if (_pointName.hasMatch(original)) names.add(original);
      }
    }
    final points = <Directory>[];
    for (final name in names) {
      final point = DataTree(Directory(p.join(recovery.path, name)));
      if (await FileSystemEntity.isLink(point.root.path)) continue;
      if (await point.previous.exists()) {
        if (await FileSystemEntity.isLink(point.previous.path)) continue;
        await point.recover();
      }
      if (await point.root.exists()) points.add(point.root);
    }
    return points..sort((a, b) => b.path.compareTo(a.path));
  }

  /// 用户取消安装后再次更新，只有最新恢复点的全部路径与内容一致才可复用。
  /// 仅在更新前使用，保留手动恢复和导入操作各自的历史记录。
  Future<Directory> checkpointForUpdate() => _queue.run(() async {
    final start = revision;
    final points = await _recoveryPoints();
    if (points.isNotEmpty) {
      final last = points.first;
      var same = false;
      try {
        same = await _matches(last);
      } on FileSystemException {
        // 无法验证的副本不得复用，下面改为另建一份。
      }
      if (revision != start) throw StateError('数据正在变化，请重试');
      if (same) return last;
    }
    return _checkpoint();
  });

  Future<bool> _matches(Directory point) async {
    final files = <String, File>{};
    await for (final entry in point.list(recursive: true, followLinks: false)) {
      if (entry is Link) return false;
      if (entry is File) {
        files[p.relative(entry.path, from: point.path)] = entry;
      }
    }
    await for (final entry in root.list(recursive: true, followLinks: false)) {
      if (entry is Link) return false;
      if (entry is! File) continue;
      final saved = files.remove(p.relative(entry.path, from: root.path));
      if (saved == null ||
          await saved.length() != await entry.length() ||
          await hash(saved) != await hash(entry)) {
        return false;
      }
    }
    return files.isEmpty;
  }

  Future<Directory> checkpoint() => _queue.run(_checkpoint);

  Future<Directory> _checkpoint() async {
    final start = revision;
    await recovery.create(recursive: true);
    await Space.check(root, await Space.size(root));
    final work = await recovery.createTemp('.partial-');
    try {
      await copy(root, work);
      if (start != revision) throw StateError('数据正在变化，请重试');
      final name =
          'v$schema-${DateTime.now().millisecondsSinceEpoch}-${const Uuid().v4()}';
      return await work.rename(p.join(recovery.path, name));
    } finally {
      if (await work.exists()) await work.delete(recursive: true);
    }
  }

  /// 旧版没有格式标记。首次迁移只新增版本元数据，不改写原始条目。
  Future<void> prepare() async {
    await recover();
    final marker = File(p.join(root.path, '.schema'));
    var version = 1;
    if (await marker.exists()) {
      version = (jsonDecode(await marker.readAsString())['version'] as int);
    }
    if (version == schema) return;
    if (version != 1) throw const FormatException('不支持的数据版本，请保留数据并检查更新');
    if (!await root.list().isEmpty) await checkpoint();
    await writeAtomic(
      marker,
      (f) => f.writeAsString(jsonEncode({'version': schema}), flush: true),
    );
  }
}
