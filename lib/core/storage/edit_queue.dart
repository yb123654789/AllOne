/// 把整个读改写操作排队。失败只返回给当前调用者，之后的操作仍然执行。
class EditQueue {
  Future<void>? _tail;

  Future<T> run<T>(Future<T> Function() action) {
    final previous = _tail ?? Future<void>.value();
    final result = previous.then((_) => action());
    // 空闲后释放旧 Future，下一批请求由自己的异步环境调度。
    late final Future<void> done;
    void release() {
      if (identical(_tail, done)) _tail = null;
    }

    done = result.then<void>((_) => release(), onError: (Object _) => release());
    _tail = done;
    return result;
  }
}
