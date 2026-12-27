import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/ui_prefs.dart';
import '../storage/storage_providers.dart';
import '../storage/ui_prefs_providers.dart';
import 'todo_models.dart';

/// 待办列表 Notifier（树形：每条目一个文件，子任务内嵌于父 JSON）。
///
/// 按调用顺序完成整个「读 → 改 → 写」，避免连续操作使用同一份旧数据。
/// 只写入发生变化的顶层文件，未读出的文件不能当作已删除条目。
class TodoListNotifier extends AsyncNotifier<List<TodoItem>> {
  static const _dir = 'todo/items';

  Future<void> _pending = Future.value();

  final _owners = <String, String>{};
  void _register(TodoItem item, String root) {
    _owners[item.id] = root;
    for (final child in item.children) {
      _register(child, root);
    }
  }

  Future<List<TodoItem>> _locate(String? id) async {
    final root = _owners[id];
    if (root != null) {
      final store = await ref.read(jsonStoreProvider.future);
      final json = await store.readForEdit('$_dir/$root.json');
      if (json != null) {
        final item = TodoItem.fromJson(json);
        if (item.id == root &&
            (id == root || _findParentId([item], id!) != null)) {
          return [item];
        }
      }
    }
    return _allFromDisk();
  }

  Future<T> _edit<T>(
    Future<T> Function(List<TodoItem>) change, {
    String? target,
  }) {
    final result = _pending.then((_) async => change(await _locate(target)));
    // 单次失败交给调用方处理，不能阻断队列中的后续操作。
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<List<TodoItem>> build() async {
    // 监听偏好：排序方式一变，列表自动重排
    final prefs = await ref.watch(uiPrefsProvider.future);
    await ref.watch(jsonStoreProvider.future);
    final mode = todoSortModeFrom(prefs.raw(UiPrefs.todoSortModeKey));
    return sortTodos(await _allFromDisk(), mode);
  }

  Future<TodoSortMode> _mode() async {
    final prefs = await ref.read(uiPrefsProvider.future);
    return todoSortModeFrom(prefs.raw(UiPrefs.todoSortModeKey));
  }

  /// 从磁盘读全部顶层待办
  Future<List<TodoItem>> _allFromDisk() async {
    final store = await ref.read(jsonStoreProvider.future);
    final list = await store.scanObjects(_dir, TodoItem.fromJson).toList();
    _owners.clear();
    for (final top in list) {
      _register(top, top.id);
    }
    return list;
  }

  // ── 排序 ────────────────────────────────────────────────────────────────

  /// 切换排序方式。切到「手动」时，若 order 还没初始化，
  /// 先把**当前显示顺序**固化下来 —— 这样切过去顺序不会突变，再从那里微调。
  Future<void> setSortMode(TodoSortMode mode) => _edit((tree) async {
    if (mode == TodoSortMode.manual &&
        tree.length > 1 &&
        tree.every((t) => t.order == 0)) {
      await _saveOrder(sortTodos(tree, await _mode()));
    }
    await _setMode(mode);
  });

  Future<void> _setMode(TodoSortMode mode) async {
    await ref
        .read(uiPrefsProvider.notifier)
        .set(UiPrefs.todoSortModeKey, mode.name);
    ref.invalidateSelf();
    // 偏好变化会使当前依赖失效，等列表重建后再执行队列中的下一次编辑。
    await future;
  }

  /// 只写入序号变化的条目。正常相邻移动只需更新两个文件。
  Future<void> _saveOrder(List<TodoItem> ordered) => _persist([
    for (var i = 0; i < ordered.length; i++)
      if (ordered[i].order != i + 1) ordered[i].copyWith(order: i + 1),
  ]);

  /// 顶层按当前显示顺序交换后切到手动排序，子任务仅改变父节点的数组。
  Future<void> moveItem(String id, int delta) => _edit((tree) async {
    if (tree.any((t) => t.id == id)) {
      final mode = await _mode();
      final ordered = sortTodos(tree, mode);
      final i = ordered.indexWhere((t) => t.id == id);
      final j = i + delta;
      if (j >= 0 && j < ordered.length) {
        final tmp = ordered[i];
        ordered[i] = ordered[j];
        ordered[j] = tmp;
      } else if (mode == TodoSortMode.manual) {
        return;
      }
      await _saveOrder(ordered);
      if (mode != TodoSortMode.manual) await _setMode(TodoSortMode.manual);
      return;
    }

    final parentId = _findParentId(tree, id);
    if (parentId == null) return;
    await _update(tree, parentId, (parent) {
      final kids = [...parent.children];
      final i = kids.indexWhere((c) => c.id == id);
      final j = i + delta;
      if (i < 0 || j < 0 || j >= kids.length) return parent;
      final tmp = kids[i];
      kids[i] = kids[j];
      kids[j] = tmp;
      return parent.copyWith(children: kids, updatedAt: DateTime.now());
    });
  });

  /// 新建条目在手动顺序里的插入位置。
  ///
  /// 返回的是**插入点的 order 值**（不是索引）：调用方会把 `>= 该值` 的条目
  /// 统一 +1 腾位，然后把新条目放在这个值上。
  /// 按截止时间找位置；没有截止时间的一律排最后。
  int _insertOrderFor(List<TodoItem> tree, TodoItem item) {
    final seq = [...tree]..sort((a, b) => a.order.compareTo(b.order));
    final d = item.deadline.date;
    if (d.isEmpty) return _nextOrder(tree);
    final target = d + item.deadline.time;
    for (final s in seq) {
      final od = s.deadline.date;
      // 遇到的第一个「无截止时间」或「比新条目晚」的条目 → 插在它前面
      if (od.isEmpty || (od + s.deadline.time).compareTo(target) > 0) {
        return s.order;
      }
    }
    return _nextOrder(tree);
  }

  int _nextOrder(List<TodoItem> tree) {
    var max = 0;
    for (final t in tree) {
      if (t.order > max) max = t.order;
    }
    return max + 1;
  }

  // ── 写入 ────────────────────────────────────────────────────────────────

  /// 保存：若 id 已存在则替换（编辑），否则作为新顶层条目插入。
  ///
  /// 新建时的落位：**手动排序**下按截止时间插到合适位置（没有截止时间排最后）；
  /// 其它排序方式下顺序由排序规则决定，这里只保证 order 单调递增。
  Future<void> saveItem(TodoItem item) => _edit((tree) async {
    // 编辑页面不负责排序，沿用磁盘上的序号。
    final updated = await _update(
      tree,
      item.id,
      (old) => item.copyWith(order: old.order),
    );
    if (updated) return;
    final order = await _mode() == TodoSortMode.manual
        ? _insertOrderFor(tree, item)
        : _nextOrder(tree);
    await _persist([
      for (final t in tree)
        if (t.order >= order) t.copyWith(order: t.order + 1),
      item.copyWith(order: order),
    ]);
  }, target: item.id);

  /// 顶层条目才有独立文件和附件目录，子任务只需更新父节点。
  Future<void> deleteItem(String id) => _edit((tree) async {
    if (tree.any((t) => t.id == id)) {
      await _persist([], removedIds: [id]);
      return;
    }
    final parentId = _findParentId(tree, id);
    if (parentId == null) return;
    await _update(
      tree,
      parentId,
      (parent) => parent.copyWith(
        children: parent.children.where((c) => c.id != id).toList(),
      ),
    );
  }, target: id);

  Future<void> setStatus(String id, TodoStatus status, {TodoStatus? expected}) => _edit((tree) async {
    if (expected != null && !tree.any((t) => t.id == id && t.status == expected)) {
      throw StateError('待办已变化');
    }
    await _update(
      tree,
      id,
      (e) => e.copyWith(status: status, updatedAt: DateTime.now()),
      completeParents: status == TodoStatus.done,
    );
  }, target: id);

  Future<void> archiveItem(String id) => _edit((tree) async {
    await _update(tree, id, (e) => _withSubtreeStatus(e, TodoStatus.archived));
  }, target: id);

  Future<void> restoreItem(String id) => _edit((tree) async {
    await _update(tree, id, (e) => _withSubtreeStatus(e, TodoStatus.pending));
  }, target: id);

  Future<void> addChild(String parentId, TodoItem child) => _edit((tree) async {
    await _update(
      tree,
      parentId,
      (e) => e.copyWith(
        children: [...e.children, child],
        updatedAt: DateTime.now(),
      ),
    );
  }, target: parentId);

  /// 只删除明确选中的顶层条目和附件。读取失败的文件原样保留。
  Future<int> purgeTrash({DateTime? before}) => _edit((tree) async {
    final victims = purgedItemIds(tree, before: before);
    await _persist([], removedIds: victims);
    return victims.length;
  });

  /// 只复制命中节点到根的路径。返回值表示是否找到目标。
  Future<bool> _update(
    List<TodoItem> tree,
    String id,
    TodoItem Function(TodoItem) change, {
    bool completeParents = false,
  }) async {
    TodoItem? visit(TodoItem node) {
      if (node.id == id) return change(node);
      for (var i = 0; i < node.children.length; i++) {
        final child = visit(node.children[i]);
        if (child == null) continue;
        if (identical(child, node.children[i])) return node;
        final children = [...node.children]..[i] = child;
        if (completeParents &&
            node.status == TodoStatus.pending &&
            children.every((c) => c.status == TodoStatus.done)) {
          return node.copyWith(
            children: children,
            status: TodoStatus.done,
            updatedAt: DateTime.now(),
          );
        }
        return node.copyWith(children: children);
      }
      return null;
    }

    for (final top in tree) {
      final next = visit(top);
      if (next == null) continue;
      if (!identical(next, top)) await _persist([next]);
      return true;
    }
    return false;
  }

  /// 找到 id 节点的**父节点** id（顶层节点返回 null）
  String? _findParentId(List<TodoItem> items, String id) {
    for (final i in items) {
      if (i.children.any((c) => c.id == id)) return i.id;
      final found = _findParentId(i.children, id);
      if (found != null) return found;
    }
    return null;
  }

  /// 递归设置整棵子树状态（用于归档 / 恢复）
  TodoItem _withSubtreeStatus(TodoItem node, TodoStatus status) {
    return node.copyWith(
      status: status,
      children: node.children
          .map((c) => _withSubtreeStatus(c, status))
          .toList(),
      updatedAt: DateTime.now(),
    );
  }

  Future<void> _persist(
    List<TodoItem> changed, {
    List<String> removedIds = const [],
  }) async {
    if (changed.isEmpty && removedIds.isEmpty) return;
    final store = await ref.read(jsonStoreProvider.future);
    try {
      for (final top in changed) {
        await store.write('$_dir/${top.id}.json', top.toJson());
      }
      for (final id in removedIds) {
        await store.delete('$_dir/$id.json');
        await store.deleteDirectory(todoMediaDir(id));
      }
      final current = state.valueOrNull;
      if (current == null || state.isLoading) {
        ref.invalidateSelf();
      } else {
        final touched = {...removedIds, ...changed.map((e) => e.id)};
        _owners.removeWhere((_, root) => touched.contains(root));
        for (final top in changed) {
          _register(top, top.id);
        }
        final next = [
          ...current.where((e) => !touched.contains(e.id)),
          ...changed,
        ];
        state = AsyncData(sortTodos(next, await _mode()));
      }
    } catch (_) {
      ref.invalidateSelf();
      rethrow;
    }
  }
}

/// 算出应被清出回收站的顶层条目 id（纯函数，便于单元测试）。
///
/// 规则：只清理状态为 `done` 或 `archived` 的**顶层**条目；
/// `before` 不为空时还要求 `updatedAt` 早于它。`pending` 的条目永不清理。
List<String> purgedItemIds(List<TodoItem> tree, {DateTime? before}) {
  return [
    for (final e in tree)
      if ((e.status == TodoStatus.done || e.status == TodoStatus.archived) &&
          (before == null || e.updatedAt.isBefore(before)))
        e.id,
  ];
}

final todoListProvider =
    AsyncNotifierProvider<TodoListNotifier, List<TodoItem>>(
      TodoListNotifier.new,
    );

/// 待办模板列表 Notifier
class TodoTemplateListNotifier extends AsyncNotifier<List<TodoTemplate>> {
  static const _dir = 'todo/templates';

  @override
  Future<List<TodoTemplate>> build() async {
    final store = await ref.watch(jsonStoreProvider.future);
    final list = await store.scanObjects(_dir, TodoTemplate.fromJson).toList();
    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list;
  }

  Future<void> save(TodoTemplate t) async {
    final store = await ref.read(jsonStoreProvider.future);
    await store.write('$_dir/${t.id}.json', t.toJson());
    ref.invalidateSelf();
  }

  Future<void> delete(String id) async {
    final store = await ref.read(jsonStoreProvider.future);
    await store.delete('$_dir/$id.json');
    ref.invalidateSelf();
  }
}

final todoTemplateListProvider =
    AsyncNotifierProvider<TodoTemplateListNotifier, List<TodoTemplate>>(
      TodoTemplateListNotifier.new,
    );

/// 待办附件目录
String todoMediaDir(String itemId) => 'todo/items/$itemId/media';
