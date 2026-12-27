import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

/// 同一 isolate 内，同一路径按调用顺序执行，其他文件之间互不阻塞。
final _pending = <String, Future<void>>{};

String? _switching;

/// 仅在两次同盘重命名之间封锁目录。已有未完成写入时放弃切换，避免覆盖新记录。
Future<void> switchWhenIdle(Directory root, Future<void> Function() swap) async {
  final path = p.normalize(root.absolute.path);
  final dir = Platform.isWindows ? path.toLowerCase() : path;
  if (_switching != null || _pending.keys.any((key) => p.isWithin(dir, key))) {
    throw StateError('有文件正在使用，请重试');
  }
  _switching = dir;
  try {
    await swap();
  } finally {
    _switching = null;
  }
}

Future<T> inFileOrder<T>(File file, Future<T> Function() action) async {
  final path = p.normalize(file.absolute.path);
  final key = Platform.isWindows ? path.toLowerCase() : path;
  if (_switching != null && p.isWithin(_switching!, key)) {
    throw StateError('正在切换数据，请稍后重试');
  }
  final previous = _pending[key];
  final done = Completer<void>();
  _pending[key] = done.future;
  try {
    if (previous != null) await previous;
    return await action();
  } finally {
    if (identical(_pending[key], done.future)) _pending.remove(key);
    // 失败只返回给本次调用者，后续操作仍可继续。
    done.complete();
  }
}

/// Windows 的索引器等外部进程可能短暂占用文件。共享冲突退避重试，拒绝访问仅短暂重试两次，仍失败则上报。
Future<void> _retrySharing(Future<void> Function() operation) async {
  for (var attempt = 0; ; attempt++) {
    try {
      await operation();
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          attempt >= 5 ||
          !(const <int>{32, 33}.contains(error.osError?.errorCode) ||
              (error.osError?.errorCode == 5 && attempt < 2))) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 20 << attempt));
    }
  }
}

/// 在目标所在目录写入独立临时文件。写入成功后直接替换，绝不提前删除旧文件。
Future<void> writeAtomic(File target, Future<void> Function(File) write) =>
    inFileOrder(target, () async {
      await target.parent.create(recursive: true);
      final tmp = File(
        p.join(target.parent.path, 'allone.${const Uuid().v4()}.tmp'),
      );
      try {
        await write(tmp);
        await _retrySharing(() => tmp.rename(target.path));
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
Future<void> deleteInOrder(File target) => inFileOrder(target, () async {
  try {
    await _retrySharing(() => target.delete());
  } on PathNotFoundException {
    // 已删除，重复请求仍然成功。
  }
});
