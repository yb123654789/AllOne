import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

/// 同一 isolate 内，同一路径按调用顺序执行，其他文件之间互不阻塞。
final _pending = <String, Future<void>>{};

Future<void> _inOrder(File file, Future<void> Function() action) async {
  final path = p.normalize(file.absolute.path);
  final key = Platform.isWindows ? path.toLowerCase() : path;
  final previous = _pending[key];
  final done = Completer<void>();
  _pending[key] = done.future;
  try {
    if (previous != null) await previous;
    await action();
  } finally {
    if (identical(_pending[key], done.future)) _pending.remove(key);
    // 失败只返回给本次调用者，后续操作仍可继续。
    done.complete();
  }
}

/// 在目标所在目录写入独立临时文件。写入成功后直接替换，绝不提前删除旧文件。
Future<void> writeAtomic(File target, Future<void> Function(File) write) =>
    _inOrder(target, () async {
      await target.parent.create(recursive: true);
      final tmp = File(p.join(target.parent.path, 'allone.${const Uuid().v4()}.tmp'));
      try {
        await write(tmp);
        await tmp.rename(target.path);
      } catch (_) {
        try {
          await tmp.delete();
        } on FileSystemException {
          // 临时文件可能尚未创建，保留原始异常。
        }
        rethrow;
      }
    });

/// 删除也要排在之前的写入之后，避免已删除的记录又被写回。
Future<void> deleteInOrder(File target) => _inOrder(target, () async {
  try {
    await target.delete();
  } on PathNotFoundException {
    // 已删除，重复请求仍然成功。
  }
});
