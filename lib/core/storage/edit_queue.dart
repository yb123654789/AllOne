/// 把整个读改写操作排队。失败只返回给当前调用者，之后的操作仍然执行。
class EditQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}
