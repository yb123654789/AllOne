import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:allone/core/storage/storage_providers.dart';
import 'package:allone/features/todo/todo_models.dart';
import 'package:allone/features/todo/todo_repository.dart';

import 'support/mem_store.dart';

class _CountingStore extends MemStore {
  final writes = <String>[];
  bool failNext = false;

  @override
  Future<void> write(String relativePath, Map<String, dynamic> json) async {
    if (failNext) {
      failNext = false;
      throw StateError('模拟写入失败');
    }
    if (relativePath.startsWith('todo/items/')) writes.add(relativePath);
    await super.write(relativePath, json);
  }
}

void main() {
  late _CountingStore store;
  late ProviderContainer container;
  late TodoListNotifier notifier;

  TodoItem item(String id, {int order = 0, List<TodoItem> children = const []}) =>
      TodoItem(
        id: id,
        order: order,
        children: children,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  void seed(TodoItem top) {
    store.objects['todo/items/${top.id}.json'] = top.toJson();
  }

  TodoItem saved(String id) =>
      TodoItem.fromJson(store.objects['todo/items/$id.json']!);

  setUp(() {
    store = _CountingStore();
    container = ProviderContainer(
      overrides: [jsonStoreProvider.overrideWith((ref) async => store)],
    );
    notifier = container.read(todoListProvider.notifier);
  });
  tearDown(() => container.dispose());

  group('待办增量保存', () {
    test('100 个顶层待办中只写目标文件，完成状态只沿祖先链传播', () async {
      for (var i = 0; i < 98; i++) {
        seed(item('other$i'));
      }
      seed(item('unrelated', children: [
        item('done').copyWith(status: TodoStatus.done),
      ]));
      seed(item('root', children: [item('p', children: [item('c')])]));
      await notifier.setStatus('c', TodoStatus.done);
      expect(store.writes, ['todo/items/root.json']);
      expect(saved('root').status, TodoStatus.done);
      expect(saved('unrelated').status, TodoStatus.pending);
    });

    test('同时添加子任务时都能保留，单次写入失败不阻塞后续操作', () async {
      seed(item('parent'));
      store.failNext = true;
      await expectLater(notifier.addChild('parent', item('x')), throwsStateError);
      await Future.wait([
        notifier.addChild('parent', item('a')),
        notifier.addChild('parent', item('b')),
      ]);
      expect(saved('parent').children.map((e) => e.id), ['a', 'b']);
    });

    test('保存和清空回收站都不会移除未读出的 JSON 或附件', () async {
      store.objects['todo/items/bad.json'] = {'id': 'bad', 'title': 1};
      store.objects['todo/items/bad/media/file'] = {'keep': true};
      seed(item('gone').copyWith(status: TodoStatus.archived));
      await notifier.saveItem(item('new'));
      expect(await notifier.purgeTrash(), 1);
      expect(store.objects, contains('todo/items/bad.json'));
      expect(store.objects, contains('todo/items/bad/media/file'));
      expect(store.objects, isNot(contains('todo/items/gone.json')));
      expect(store.writes, ['todo/items/new.json']);
    });

    test('编辑保留手动序号，相邻移动只写两条', () async {
      seed(item('a', order: 1));
      seed(item('b', order: 2));
      seed(item('c', order: 3));
      await notifier.setSortMode(TodoSortMode.manual);
      await notifier.saveItem(item('c').copyWith(title: '修改'));
      expect(saved('c').order, 3);
      store.writes.clear();
      await notifier.moveItem('c', -1);
      expect(store.writes, unorderedEquals(['todo/items/b.json', 'todo/items/c.json']));
      expect(saved('c').order, 2);
    });
  });
}
