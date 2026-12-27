import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'atomic_file.dart';
import 'data_tree.dart';
import 'vault.dart';
import 'record_index.dart';
import 'edit_queue.dart';

/// 通用 JSON 文件存储引擎。
///
/// 设计要点：
/// - 原子写入：先写临时文件再替换，避免写一半损坏导致数据丢失。
/// - 每个条目独立文件，单文件损坏不影响其他条目。
/// - 纯文本 UTF-8，格式通用，可直接用 U 盘复制备份。
class JsonStore {
  final Directory root;

  JsonStore(this.root, {this.useIndex = true});
  final bool useIndex;

  RecordIndex? _index;
  int _generation = DataTree.generation;
  final _indexReads = EditQueue();
  void resetIndex() {
    _index?.close();
    _index = null;
  }

  void _changed(String path, String? text) {
    final dir = p.posix.dirname(path);
    if (_index?.ready(dir) != true || !path.endsWith('.json')) return;
    try {
      _index!.put(
        dir,
        p.posix.basename(path),
        text == null ? null : jsonDecode(text) as Map<String, dynamic>,
      );
    } catch (_) {
      resetIndex();
    }
  }

  /// 首次按批建立缓存，以后只替换有变化的行。缓存不可用时回退到源记录。
  Future<List<Map<String, dynamic>>?> indexed(
    String dir, {
    String query = '',
    int limit = -1,
    int offset = 0,
  }) => !useIndex
      ? Future.value(null)
      : _indexReads.run(() async {
          try {
            if (_generation != DataTree.generation) {
              resetIndex();
              _generation = DataTree.generation;
            }
            final index = _index ??= RecordIndex();
            if (!index.ready(dir)) {
              final start = DataTree.revision;
              index.clear(dir);
              final names = await listFiles(dir);
              for (var i = 0; i < names.length; i += 8) {
                final batch = names.skip(i).take(8).toList();
                final rows = await Future.wait(
                  batch.map((name) => read('$dir/$name')),
                );
                if (_index != index) return null;
                index.addBatch(dir, batch, rows);
              }
              if (start != DataTree.revision || _index != index) return null;
              index.markReady(dir);
            }
            return index.query(dir, query: query, limit: limit, offset: offset);
          } catch (_) {
            resetIndex();
            return null;
          }
        });

  Future<Map<String, Map<String, int>>> dates(
    String dir,
    String from,
    String through,
  ) async {
    await indexed(dir, limit: 0);
    if (_index?.ready(dir) == true) {
      try {
        return _index!.dates(dir, from, through);
      } catch (_) {
        resetIndex();
      }
    }
    final result = <String, Map<String, int>>{};
    for (final name in await listFiles(dir)) {
      final map = await read('$dir/$name');
      if (map == null) continue;
      result[name] = {
        for (final e in map.entries)
          if (e.value is num &&
              e.key.compareTo(from) >= 0 &&
              e.key.compareTo(through) <= 0)
            e.key: (e.value as num).toInt(),
      };
    }
    return result;
  }

  Stream<T> indexedObjects<T>(
    String dir,
    T Function(Map<String, dynamic>) decode, {
    String query = '',
  }) async* {
    final rows = await indexed(dir, query: query);
    if (rows == null) {
      yield* scanObjects(dir, decode);
      return;
    }
    for (final row in rows) {
      try {
        yield decode(row);
      } on TypeError {
        continue;
      } on FormatException {
        continue;
      }
    }
  }

  String _path(String relative) {
    final parts = relative.replaceAll('\\', '/').split('/');
    if (parts.any(
      (part) =>
          part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.contains(':') ||
          part.contains('\x00'),
    )) {
      throw const FormatException('无效的数据路径');
    }
    return p.joinAll([root.path, ...parts]);
  }

  /// 只有确实不存在才可初始化新文件。读权限异常和损坏不能当成空数据。
  Future<T?> _strict<T>(String relativePath) async {
    try {
      final value = jsonDecode(await Vault.readText(File(_path(relativePath))));
      if (value is! T) throw const FormatException('记录格式异常，已保留原件');
      return value;
    } on PathNotFoundException {
      return null;
    }
  }

  Future<Map<String, dynamic>?> readForEdit(String path) =>
      _strict<Map<String, dynamic>>(path);

  Future<List<Map<String, dynamic>>> listForEdit(String path) async {
    final values = await _strict<List<dynamic>>(path);
    return values?.cast<Map<String, dynamic>>().toList() ?? [];
  }

  /// 读取 JSON 文件；不存在或损坏时返回 null。
  Future<Map<String, dynamic>?> read(String relativePath) async {
    final file = File(_path(relativePath));
    try {
      final text = await Vault.readText(file);
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      return null;
    } catch (_) {
      // 单文件损坏不影响整体：返回 null 由调用方处理
      return null;
    }
  }

  /// 读取 JSON 数组文件；不存在或损坏时返回空列表。
  Future<List<Map<String, dynamic>>> readList(String relativePath) async {
    final file = File(_path(relativePath));
    try {
      final decoded = jsonDecode(await Vault.readText(file));
      if (decoded is List) {
        return decoded.whereType<Map<String, dynamic>>().toList();
      }
      return [];
    } catch (_) {
      return [];
    }
  }

  /// 每批最多打开 8 个文件，按目录枚举顺序返回，避免一次加载全部原始 JSON。
  Stream<T> scanObjects<T>(
    String relativeDir,
    T Function(Map<String, dynamic>) decode,
  ) async* {
    const batchSize = 8;
    final files = await listFiles(relativeDir);
    for (var start = 0; start < files.length; start += batchSize) {
      final batch = files.skip(start).take(batchSize);
      final records = await Future.wait(
        batch.map((name) => read('$relativeDir/$name')),
      );
      for (final json in records) {
        if (json == null) continue;
        final T item;
        try {
          item = decode(json);
        } on TypeError {
          // 手工修改过的字段类型不正确时，保留原文件，继续读取其余记录。
          continue;
        } on FormatException {
          continue;
        }
        yield item;
      }
    }
  }

  /// 原子写入 JSON 文件（自动创建父目录）。
  Future<void> write(String relativePath, Map<String, dynamic> json) async {
    await writeText(
      relativePath,
      const JsonEncoder.withIndent('  ').convert(json),
    );
  }

  /// 原子写入 JSON 数组文件。
  Future<void> writeList(
    String relativePath,
    List<Map<String, dynamic>> json,
  ) async {
    await writeText(
      relativePath,
      const JsonEncoder.withIndent('  ').convert(json),
    );
  }

  /// 覆盖写入原始文本（用于导出通用格式）。
  Future<void> writeText(String relativePath, String content) {
    final file = File(_path(relativePath));
    return Vault.write(file, utf8.encode(content)).then((_) {
      DataTree.revision++;
      _changed(relativePath, content);
    });
  }

  Future<String?> readText(String relativePath) async {
    final file = File(_path(relativePath));
    try {
      return await Vault.readText(file);
    } catch (_) {
      return null;
    }
  }

  /// 删除文件（不存在时静默成功）。
  Future<void> delete(String relativePath) async {
    final file = File(_path(relativePath));
    await deleteInOrder(file);
    _changed(relativePath, null);
    DataTree.revision++;
  }

  /// 原子写入二进制文件（自动创建父目录）。
  ///
  /// 用于把附件（例如从 PDF 里抽出的照片）落盘；
  /// 与 [write] 一样先写 `.tmp` 再替换，避免写一半留下坏文件。
  Future<void> writeBytes(String relativePath, List<int> bytes) async {
    final file = File(_path(relativePath));
    await Vault.write(file, bytes);
    DataTree.revision++;
  }

  /// 递归删除一个目录（用于删除条目时一并清理其附件目录）。
  ///
  /// 目录不存在时幂等，其他错误传给调用者。
  Future<void> deleteDirectory(String relativeDir) async {
    final dir = Directory(_path(relativeDir));
    try {
      await dir.delete(recursive: true);
      resetIndex();
      DataTree.revision++;
    } on PathNotFoundException {
      return;
    }
  }

  Future<int> deleteFilesWithPrefix(String relativeDir, String prefix) async {
    final dir = Directory(_path(relativeDir));
    if (!await dir.exists()) return 0;
    var removed = 0;
    await for (final e in dir.list(followLinks: false)) {
      if (e is File && p.basename(e.path).startsWith(prefix)) {
        await deleteInOrder(e);
        _changed('$relativeDir/${p.basename(e.path)}', null);
        DataTree.revision++;
        removed++;
      }
    }
    if (removed > 0 && await dir.list().isEmpty) await dir.delete();
    return removed;
  }

  /// 列出某目录下的文件（不含 .tmp）。
  Future<List<String>> listFiles(
    String relativeDir, {
    String extension = '.json',
  }) async {
    final dir = Directory(_path(relativeDir));
    try {
      if (!await dir.exists()) return [];
      return await dir
          .list(followLinks: false)
          .where(
            (e) =>
                e is File &&
                e.path.endsWith(extension) &&
                !e.path.endsWith('.tmp'),
          )
          .map((e) => e.path.split(Platform.pathSeparator).last)
          .toList();
    } on PathNotFoundException {
      return [];
    }
  }
}
