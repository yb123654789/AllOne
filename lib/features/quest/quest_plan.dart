import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/todo/todo_models.dart';
import '../../core/todo/todo_repository.dart';
import 'quest_models.dart';
import 'quest_repository.dart';

enum StepKind { todo, milestone, child, resume, finish, plan }

typedef QuestStep = ({StepKind kind, String label, String id, Quest owner});

/// 一次汇总整个项目。把执行中的具体待办优先提到总览，跳过已结束和暂停的分支。
class QuestPlan {
  final Map<String, List<Quest>> children = {};
  final Map<String, QuestStep> next = {};
  final Map<String, DateTime> last = {};
  final Map<String, TodoItem> todos;
  final Map<String, double> progress;
  final Set<String> _seen = {};

  QuestPlan(List<Quest> quests, Map<String, List<InvestLog>> logs,
      QuestWeights weights, this.todos)
      : progress = QuestLogic.progressMap(quests, logs, weights) {
    for (final q in quests) {
      if (!q.archived) (children[q.parentId] ??= []).add(q);
    }
    for (final list in children.values) {
      list.sort((a,b) {
        final result = a.order.compareTo(b.order);
        return result == 0 ? a.updatedAt.compareTo(b.updatedAt) : result;
      });
    }
    for (final q in quests) {
      if (!q.archived) _collect(q, logs);
    }
  }

  void _collect(Quest q, Map<String, List<InvestLog>> logs) {
    if (!_seen.add(q.id)) return;
    var date = QuestLogic.lastActivityAt(q, logs[q.id] ?? const []);
    QuestStep? action;
    for (final id in q.todoIds) {
      final todo = todos[id];
      if (todo == null || todo.status == TodoStatus.archived) continue;
      if (todo.updatedAt.isAfter(date)) date = todo.updatedAt;
      if (todo.status == TodoStatus.pending) {
        action ??= (kind: StepKind.todo, label: todo.title.isEmpty ? '无标题待办' : todo.title,
            id: id, owner: q);
      }
    }
    final kids = children[q.id] ?? const <Quest>[];
    QuestStep? branch;
    Quest? paused;
    for (final child in kids) {
      _collect(child, logs);
      final when = last[child.id];
      if (when != null && when.isAfter(date)) date = when;
      if (child.status == QuestStatus.paused) paused ??= child;
      if (child.status != QuestStatus.active) continue;
      final step = next[child.id];
      if (step?.kind == StepKind.todo) action ??= step;
      branch ??= step == null || step.kind == StepKind.plan
          ? (kind: StepKind.child, label: child.title, id: child.id, owner: child)
          : step;
    }
    last[q.id] = date;
    if (!q.isLive) return;
    if (q.status == QuestStatus.paused) {
      next[q.id] = (kind: StepKind.resume, label: q.title, id: q.id, owner: q);
      return;
    }
    action ??= branch;
    for (final m in q.milestones) {
      if (!m.done) {
        action ??= (kind: StepKind.milestone, label: m.title, id: m.id, owner: q);
        break;
      }
    }
    if (action == null && paused != null) {
      action = (kind: StepKind.resume, label: paused.title, id: paused.id, owner: paused);
    }
    final ready = kids.isNotEmpty || q.usesMilestones || q.manualProgress >= 100;
    next[q.id] = action ?? (kind: ready ? StepKind.finish : StepKind.plan,
        label: q.title, id: q.id, owner: q);
  }
}

final questPlanProvider = Provider<QuestPlan>((ref) {
  final quests = ref.watch(questListProvider).valueOrNull ?? const <Quest>[];
  final linked = quests.any((q) => !q.archived && q.todoIds.isNotEmpty);
  final items = linked
      ? ref.watch(todoListProvider).valueOrNull ?? const <TodoItem>[]
      : const <TodoItem>[];
  return QuestPlan(quests, ref.watch(questLogProvider).valueOrNull ?? const {},
      ref.watch(questWeightsProvider), {for (final item in items) item.id: item});
});
