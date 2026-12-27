import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/app_paths.dart';
import '../../core/todo/todo_models.dart';
import '../../core/todo/todo_repository.dart';
import 'quest_models.dart';
import 'quest_repository.dart';

/// 完成后卡片可能立即被筛选器移除，因此消息和撤销由外层页面承接。
Future<void> changeQuestStatus(BuildContext context, WidgetRef ref, Quest q,
    QuestStatus target, {VoidCallback? onBlocked}) async {
  final messenger = ScaffoldMessenger.of(context);
  final repo = ref.read(questListProvider.notifier);
  final before = q.status;
  if (before == target) return;
  Future<String?> apply(QuestStatus next, QuestStatus expected) async {
    try {
      return await repo.setStatus(q.id, next, expected: expected);
    } catch (_) {
      return '未能保存状态，请重试';
    }
  }
  final error = await apply(target, before);
  if (!messenger.mounted) return;
  if (error != null && target == QuestStatus.done) onBlocked?.call();
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(error ?? '「${q.title}」${q.copyWith(status: target).statusLabel}'),
      action: error != null ? null : SnackBarAction(label: '撤销', onPressed: () async {
        final problem = await apply(before, target);
        if (problem != null && messenger.mounted) {
          messenger.showSnackBar(SnackBar(content: Text(problem)));
        }
      }),
    ));
}

Future<void> toggleAction(BuildContext context, WidgetRef ref, TodoItem item) async {
  if (item.status == TodoStatus.archived) return;
  final messenger = ScaffoldMessenger.of(context);
  final repo = ref.read(todoListProvider.notifier);
  try {
    final target = item.status == TodoStatus.pending ? TodoStatus.done : TodoStatus.pending;
    await repo.setStatus(item.id, target, expected: item.status);
    if (!messenger.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(target == TodoStatus.done ? '待办已完成' : '待办已恢复'),
        action: SnackBarAction(label: '撤销', onPressed: () async {
          try {
            await repo.setStatus(item.id, item.status, expected: target);
          } catch (_) {
            if (messenger.mounted) messenger.showSnackBar(const SnackBar(content: Text('撤销失败，请检查待办')));
          }
        }),
      ));
  } catch (_) {
    if (messenger.mounted) messenger.showSnackBar(const SnackBar(content: Text('未能更新待办')));
  }
}

Future<void> addQuestSteps(BuildContext context, WidgetRef ref, Quest parent,
    {bool children = false}) async {
  final quests = ref.read(questListProvider.notifier);
  final todos = ref.read(todoListProvider.notifier);
  final count = await showDialog<int>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _AddSteps(parent: parent, children: children,
      save: (titles, saved) async {
        if (children) {
          await quests.createChildren(parent.id, titles, onSaved: saved);
        } else {
          final now = DateTime.now();
          final id = AppPaths.newId();
          await todos.saveItem(TodoItem(id: id, title: titles.single, createdAt: now, updatedAt: now));
          try {
            await quests.linkTodo(parent.id, id);
            saved();
          } catch (_) {
            throw const FormatException('待办已保存，关联失败。请在详情中关联已有待办。');
          }
        }
      }),
  );
  if (count == null || count == 0 || !context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(children ? '已添加 $count 个子项目' : '已添加到待办，并关联「${parent.title}」')));
}

class _AddSteps extends StatefulWidget {
  final Quest parent;
  final bool children;
  final Future<void> Function(List<String>, VoidCallback) save;
  const _AddSteps({required this.parent, required this.children, required this.save});
  @override
  State<_AddSteps> createState() => _AddStepsState();
}

class _AddStepsState extends State<_AddSteps> {
  final _text = TextEditingController();
  bool _saving = false;
  int _count = 0;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final lines = _text.text.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (lines.isEmpty) {
      setState(() => _error = '请输入名称');
      return;
    }
    setState(() { _saving = true; _error = null; });
    final before = _count;
    try {
      await widget.save(lines, () => _count++);
    } catch (e) {
      if (!mounted) return;
      if (e is FormatException && e.message.startsWith('待办已保存')) {
        _text.clear();
        _error = e.message;
      } else {
        _text.text = lines.skip(_count - before).join('\n');
        _error = '保存失败，已保留未保存的内容';
      }
      setState(() => _saving = false);
      return;
    }
    if (mounted) Navigator.pop(context, _count);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(widget.children ? '拆分子项目' : '添加到待办'),
      content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.parent.title, maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 12),
          TextField(
            controller: _text, autofocus: true, readOnly: _saving,
            minLines: widget.children ? 3 : 1, maxLines: widget.children ? 6 : 1,
            textInputAction: widget.children ? TextInputAction.newline : TextInputAction.done,
            onSubmitted: widget.children ? null : (_) => _submit(),
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: widget.children ? '每行一个子项目' : '下一步做什么？',
              hintText: widget.children ? '收集资料\n写初稿\n修改定稿' : '例如，整理第一章的错题',
              errorText: _error, errorMaxLines: 4,
            ),
          ),
        ])),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.pop(context, _count),
            child: const Text('取消')),
        FilledButton(onPressed: _saving ? null : _submit,
            child: Text(_saving ? '保存中…' : widget.children ? '添加子项目' : '添加并关联')),
      ],
    ),
  );
}
