import 'dart:convert';
import 'dart:io';

import 'atomic_file.dart';

/// 通用 JSON 文件存储引擎。
///
/// 设计要点：
/// - 原子写入：先写临时文件再替换，避免写一半损坏导致数据丢失。
/// - 每个条目独立文件，单文件损坏不影响其他条目。
/// - 纯文本 UTF-8，格式通用，可直接用 U 盘复制备份。
class JsonStore {
  final Directory root;

  JsonStore(this.root);

  /// 读取 JSON 文件；不存在或损坏时返回 null。
  Future<Map<String, dynamic>?> read(String relativePath) async {
    final file = File('${root.path}${Platform.pathSeparator}$relativePath');
    try {
      final text = await file.readAsString();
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
    final file = File('${root.path}${Platform.pathSeparator}$relativePath');
    try {
      final decoded = jsonDecode(await file.readAsString());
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
    await writeText(relativePath, const JsonEncoder.withIndent('  ').convert(json));
  }

  /// 原子写入 JSON 数组文件。
  Future<void> writeList(
    String relativePath,
    List<Map<String, dynamic>> json,
  ) async {
    await writeText(relativePath, const JsonEncoder.withIndent('  ').convert(json));
  }

  /// 覆盖写入原始文本（用于导出通用格式）。
  Future<void> writeText(String relativePath, String content) {
    final file = File('${root.path}${Platform.pathSeparator}$relativePath');
    return writeAtomic(file, (tmp) => tmp.writeAsString(content, flush: true));
  }

  Future<String?> readText(String relativePath) async {
    final file = File('${root.path}${Platform.pathSeparator}$relativePath');
    try {
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }

  /// 删除文件（不存在时静默成功）。
  Future<void> delete(String relativePath) async {
    final file = File('${root.path}${Platform.pathSeparator}$relativePath');
    try {
      await deleteInOrder(file);
    } catch (_) {}
  }

  /// 原子写入二进制文件（自动创建父目录）。
  ///
  /// 用于把附件（例如从 PDF 里抽出的照片）落盘；
  /// 与 [write] 一样先写 `.tmp` 再替换，避免写一半留下坏文件。
  Future<void> writeBytes(String relativePath, List<int> bytes) async {
    final file = File('${root.path}${Platform.pathSeparator}$relativePath');
    await writeAtomic(file, (tmp) => tmp.writeAsBytes(bytes, flush: true));
  }

  /// 递归删除一个目录（用于删除条目时一并清理其附件目录）。
  ///
  /// 目录不存在时静默成功（幂等）；删除失败不抛出，避免影响主流程。
  /// 例：`deleteDirectory('todo/items/$id/media')`。
  Future<void> deleteDirectory(String relativeDir) async {
    final dir = Directory('${root.path}${Platform.pathSeparator}$relativeDir');
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // 容错：与 delete() 一致，删除失败静默
    }
  }

  /// 删除某目录下所有以 [prefix] 开头的文件（只删文件，不动子目录），
  /// 全部删光后清理该空目录。
  ///
  /// 用于「扁平命名、同一实体占多个文件」的场景，
  /// 例如记账流水 `ledger/transactions/<accountId>_<yyyy-MM>.json`
  /// 在删除账户时需要按 `<accountId>_` 前缀一并清理。
  ///
  /// 返回实际删除的文件数；目录不存在或失败时静默（不抛出）。
  Future<int> deleteFilesWithPrefix(String relativeDir, String prefix) async {
    final dir = Directory('${root.path}${Platform.pathSeparator}$relativeDir');
    var removed = 0;
    try {
      if (!await dir.exists()) return 0;
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final name = e.path.split(Platform.pathSeparator).last;
        if (!name.startsWith(prefix)) continue;
        try {
          await e.delete();
          removed++;
        } catch (_) {
          // 单个文件删除失败不影响其余
        }
      }
      if (removed > 0 && await dir.list().isEmpty) {
        await dir.delete();
      }
    } catch (_) {
      // 容错：与 delete() 一致，删除失败静默
    }
    return removed;
  }

  /// 列出某目录下的文件（不含 .tmp）。
  Future<List<String>> listFiles(
    String relativeDir, {
    String extension = '.json',
  }) async {
    final dir = Directory('${root.path}${Platform.pathSeparator}$relativeDir');
    try {
      if (!await dir.exists()) return [];
      return await dir
          .list()
          .where(
            (e) =>
                e is File &&
                e.path.endsWith(extension) &&
                !e.path.endsWith('.tmp'),
          )
          .map((e) => e.path.split(Platform.pathSeparator).last)
          .toList();
    } catch (_) {
      return [];
    }
  }
}
