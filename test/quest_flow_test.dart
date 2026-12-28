import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:allone/core/storage/storage_providers.dart';
import 'package:allone/features/quest/quest_models.dart';
import 'package:allone/features/quest/quest_page.dart';
import 'package:allone/features/quest/quest_plan.dart';
import 'package:allone/features/quest/quest_repository.dart';
import 'package:allone/features/todo/todo_models.dart';
import 'package:allone/features/todo/todo_repository.dart';
import 'support/mem_store.dart';

class _TestStore extends MemStore {
  bool interrupt = false;
  String? failOnce;
  @override
  Future<void> write(String path, Map<String, dynamic> json) async {
    if (interrupt && path.startsWith('quest/') && objects.keys.any((k)=>k.startsWith('todo/items/'))) {
      interrupt = false;
      throw StateError('模拟待办落盘后中断');
    }
    if (failOnce != null && json['title'] == failOnce) {
      failOnce = null;
      throw StateError('模拟写入失败');
    }
    await super.write(path, json);
  }
}

void main() {
  late _TestStore store;
  late ProviderContainer scope;
  final now = DateTime(2026, 3, 1);
  final root = Quest(id: 'p', title: '期末复习', category: '学习', createdAt: now, updatedAt: now);
  final leaf = Quest(id: 'a', title: '计组', parentId: 'p', manualProgress: 20,
      createdAt: now, updatedAt: now);

  setUp(() async {
    store = _TestStore();
    scope = ProviderContainer(overrides: [
      jsonStoreProvider.overrideWith((_) async => store),
    ]);
    await store.write('quest/quests/p.json', root.toJson());
  });
  tearDown(() => scope.dispose());

  Future<Quest> read(String id) async =>
      Quest.fromJson((await store.read('quest/quests/$id.json'))!);

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope, child: const MaterialApp(home: QuestPage()),
    ));
    await tester.pumpAndSettle();
  }

  test('完成后父进度更新，重新打开恢复原进度，放弃的分支不稀释进度', () {
    final ignored = Quest(id: 'b', parentId: 'p', status: QuestStatus.dropped,
        createdAt: now, updatedAt: now);
    final done = leaf.copyWith(status: QuestStatus.done);
    expect(QuestLogic.progressMap([root, done, ignored], {})['p'], 1);
    expect(done.manualProgress, 20);
    expect(QuestLogic.progressMap([root, done.copyWith(status: QuestStatus.active), ignored], {})['p'], .2);
  });

  test('子项目的待办及最近活动提到总览，暂停分支不抢占下一步', () {
    final later = now.add(const Duration(days: 18));
    final task = TodoItem(id: 't', title: '做一道地址换算', createdAt: later, updatedAt: later);
    final child = leaf.copyWith(todoIds: ['t']);
    final plan = QuestPlan([root, child], {}, QuestWeights.defaults, {'t': task});
    expect(plan.next['p']!.kind, StepKind.todo);
    expect(plan.next['p']!.owner.id, 'a');
    expect(plan.last['p'], later);
    final paused = QuestPlan([root, child.copyWith(status: QuestStatus.paused)],
        {}, QuestWeights.defaults, {'t': task});
    expect(paused.next['p']!.kind, StepKind.resume);
  });

  test('连续修改不相互覆盖，过期的撤销不改变新状态', () async {
    final n = scope.read(questListProvider.notifier);
    await Future.wait([
      n.addMilestone('p', '第一轮'), n.linkTodo('p', 't'), n.togglePin('p'),
    ]);
    final saved = await read('p');
    expect(saved.milestones.single.title, '第一轮');
    expect(saved.todoIds, ['t']);
    expect(saved.pinned, isTrue);
    await n.setStatus('p', QuestStatus.paused);
    expect(await n.setStatus('p', QuestStatus.active, expected: QuestStatus.done), isNotNull);
    expect((await read('p')).status, QuestStatus.paused);
  });

  testWidgets('总览就能创建待办、完成和撤销，待办模块修改后总览同步', (tester) async {
    await open(tester);
    await tester.tap(find.text('添加下一步到待办'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '做两道题');
    await tester.tap(find.text('添加并关联'));
    await tester.pumpAndSettle();
    final id = (await read('p')).todoIds.single;
    expect((await scope.read(todoListProvider.future)).single.title, '做两道题');
    expect(find.textContaining('待办 · 做两道题'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('step-p')));
    await tester.pumpAndSettle();
    expect((await store.read('todo/items/$id.json'))!['status'], 'done');
    expect((await read('p')).status, QuestStatus.active);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect((await store.read('todo/items/$id.json'))!['status'], 'pending');
    await scope.read(todoListProvider.notifier).setStatus(id, TodoStatus.done);
    await tester.pumpAndSettle();
    expect(find.textContaining('待办 · 做两道题'), findsNothing);
  });

  testWidgets('批量拆分后原地展开，保留顺序与父分类，完成后能撤销', (tester) async {
    await open(tester);
    await tester.tap(find.text('拆分'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), ' 计组 \n\nJava');
    await tester.tap(find.text('添加子项目'));
    await tester.pumpAndSettle();
    final kids = QuestLogic.childrenOf(await scope.read(questListProvider.future), 'p');
    expect(kids.map((q) => q.title), ['计组', 'Java']);
    expect(kids.every((q) => q.category == '学习'), isTrue);
    expect(find.text('计组'), findsOneWidget);
    final finish = find.byTooltip('标记完成').first;
    await tester.ensureVisible(finish);
    await tester.tap(finish);
    await tester.pumpAndSettle();
    expect((await read(kids.first.id)).status, QuestStatus.done);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect((await read(kids.first.id)).status, QuestStatus.active);
  });

  test('原父任务已移走时，恢复子项目后仍能在总览找到', () async {
    final n = scope.read(questListProvider.notifier);
    await store.write('quest/quests/a.json', leaf.toJson());
    expect(await n.archive('a'), isNull);
    expect(await n.archive('p'), isNull);
    await expectLater(n.linkTodo('p', 't'), throwsStateError);
    await n.restore('a');
    expect((await read('a')).parentId, isEmpty);
    expect(QuestLogic.roots(await scope.read(questListProvider.future)).single.id, 'a');
    expect((await read('p')).archived, isTrue);
  });

  testWidgets('拆分中途写入失败只重试剩余内容，不产生重复', (tester) async {
    await open(tester);
    store.failOnce = '第二步';
    await tester.tap(find.text('拆分'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '第一步\n第二步\n第三步');
    await tester.tap(find.text('添加子项目'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '第二步\n第三步');
    await tester.tap(find.text('添加子项目'));
    await tester.pumpAndSettle();
    final kids = QuestLogic.childrenOf(await scope.read(questListProvider.future), 'p');
    expect(kids.map((q) => q.title), ['第一步', '第二步', '第三步']);
  });

  testWidgets('展开后直接给子项目加待办，父任务可勾选同一条', (tester) async {
    await store.write('quest/quests/a.json', leaf.toJson());
    await open(tester);
    await tester.tap(find.byTooltip('展开子项目'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('调整 / 操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加下一步到待办'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '复习缓存');
    await tester.tap(find.text('添加并关联'));
    await tester.pumpAndSettle();
    expect((await read('p')).todoIds, isEmpty);
    expect((await read('a')).todoIds.single, (await scope.read(todoListProvider.future)).single.id);
    expect(find.text('待办 · 计组 · 复习缓存'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('step-p')));
    await tester.pumpAndSettle();
    expect((await scope.read(todoListProvider.future)).single.status, TodoStatus.done);
  });

  testWidgets('待办落盘后中断，重新打开仍关联且重试不重复', (tester) async {
    await open(tester);
    store.interrupt = true;
    await tester.tap(find.text('添加下一步到待办'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '复习缓存');
    await tester.tap(find.text('添加并关联'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    scope.dispose();
    scope = ProviderContainer(overrides:[jsonStoreProvider.overrideWith((_) async => store)]);
    await open(tester);
    final original = (await scope.read(todoListProvider.future)).single;
    expect((await read('p')).todoIds, [original.id]);
    await tester.tap(find.byTooltip('加待办'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '复习缓存');
    await tester.tap(find.text('添加并关联'));
    await tester.pumpAndSettle();
    expect((await scope.read(todoListProvider.future)).single.id, original.id);
    expect((await read('p')).todoIds, [original.id]);
  });

  test('中断在待办落盘前只撤销本次预留，正常同名创建不合并', () async {
    const missing = '20261228000000-00001';
    await store.write('quest/quests/p.json', {
      ...root.copyWith(todoIds: ['existing',missing]).toJson(),
      'pendingTodoId': missing,
    });
    await scope.read(questListProvider.future);
    expect((await read('p')).todoIds, ['existing']);
    final n = scope.read(questListProvider.notifier);
    await n.createLinkedTodo('p','复习');
    await n.createLinkedTodo('p','复习');
    expect((await read('p')).todoIds.toSet(),hasLength(3));
    expect(await scope.read(todoListProvider.future),hasLength(2));
  });

  testWidgets('主任务可直接勾选，撤销恢复暂停状态', (tester) async {
    await store.write('quest/quests/p.json', root.copyWith(status: QuestStatus.paused).toJson());
    await open(tester);
    await tester.tap(find.byKey(const ValueKey('finish-p')));
    await tester.pumpAndSettle();
    expect((await read('p')).status, QuestStatus.done);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect((await read('p')).status, QuestStatus.paused);
  });

  testWidgets('在已结束筛选里新建目标，保存后回到能看到它的列表', (tester) async {
    await open(tester);
    await tester.tap(find.text('已结束'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新任务'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), '剪辑作业');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('剪辑作业'), findsOneWidget);
  });

  testWidgets('窄屏总览展开和详情页都不溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await store.write('quest/quests/a.json', leaf.toJson());
    await open(tester);
    await tester.tap(find.byTooltip('展开子项目'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('期末复习'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
