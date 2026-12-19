import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../storage/edit_queue.dart';
import '../storage/json_store.dart';
import '../storage/storage_providers.dart';

/// 日记和笔记共用的草稿生命周期。编辑既有条目也只写独立草稿。
mixin DraftEditor<T extends ConsumerStatefulWidget>
    on ConsumerState<T>, WidgetsBindingObserver {
  String get draftPath;
  Map<String, dynamic> snapshot();
  void restoreFields(Map<String, dynamic> data);
  Future<Object?> commitEntry();
  List<TextEditingController> get fields;
  String get mediaPath;
  Future<void> saveFromKeyboard();
  final _writes = EditQueue();
  final _added = <String>{};
  late final JsonStore _store;
  Timer? _timer;
  bool _ready = false, _dirty = false, _done = false, _saving = false;
  final _notice = ValueNotifier<String>('');

  void beginDraft() {
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        _store = await ref.read(jsonStoreProvider.future);
        final data = await _store.readForEdit(draftPath);
        if (!mounted) return;
        if (data != null) {
          restoreFields(data);
          _added.addAll((data['_added'] as List? ?? []).whereType<String>());
          _notice.value = '已恢复草稿';
        }
        for (final c in fields) {
          c.addListener(markDraft);
        }
        setState(() {});
        _ready = true;
      } catch (_) {
        if (mounted) setState(() => _notice.value = '草稿读取失败，已保留原文件');
      }
    });
  }

  void addedFile(String name) {
    _added.add(name);
    markDraft();
  }

  void markDraft() {
    if (!_ready || _done || _saving) return;
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 500), _flush);
  }

  void _flush() {
    if (!_dirty || _done || !_ready) return;
    _timer?.cancel();
    _dirty = false;
    final path = draftPath;
    final data = {...snapshot(), '_added': _added.toList()};
    _writes
        .run(() => _store.write(path, data))
        .then(
          (_) {
            if (mounted && !_done) _notice.value = '草稿已保存';
          },
          onError: (Object e) {
            _dirty = true;
            if (mounted) _notice.value = '草稿未保存，请重试';
          },
        );
  }

  Future<void> saveDraft({bool discard = false}) async {
    if (!_ready || _done || _saving) return;
    if (discard) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('放弃草稿？'),
          content: const Text('已正式保存的原文不受影响。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('继续编辑'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('放弃草稿'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    _flush();
    setState(() => _saving = true);
    try {
      final keep = discard
          ? <String>{}
          : (snapshot()['media'] as List? ?? [])
                .map((e) => e['file'])
                .whereType<String>()
                .toSet();
      final dir = mediaPath;
      final path = draftPath;
      Object? result;
      await _writes.run(() async {
        if (!discard) result = await commitEntry();
        if (discard && dir.endsWith('/media')) {
          final saved = await _store.readForEdit(
            "${dir.substring(0, dir.length - 6)}.json",
          );
          keep.addAll(
            (saved?['media'] as List? ?? [])
                .map((e) => e['file'])
                .whereType<String>(),
          );
        }
        await _store.delete(path);
        for (final name in _added.difference(keep)) {
          if (name.isNotEmpty && !name.contains('/') && !name.contains('\\')) {
            await _store.delete('$dir/$name');
          }
        }
      });
      _done = true;
      if (mounted) {
        setState(() => _saving = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.pop(context, result);
        });
      }
    } catch (_) {
      _dirty = true;
      if (mounted) _notice.value = '保存失败，请检查空间并重试';
    } finally {
      if (mounted && _saving) {
        setState(() {});
        _saving = false;
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _flush();
  }

  void endDraft() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _flush();
    _notice.dispose();
  }

  Widget draftFrame(Widget body) {
    if (!_ready) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(
          child: _notice.value.isEmpty
              ? const CircularProgressIndicator()
              : Text(_notice.value),
        ),
      );
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true):
            saveFromKeyboard,
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true):
            saveFromKeyboard,
      },
      child: PopScope(
        canPop: !_saving || _done,
        child: AbsorbPointer(
          absorbing: _saving,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: body,
            ),
          ),
        ),
      ),
    );
  }

  Widget draftLabel() => ValueListenableBuilder<String>(
    valueListenable: _notice,
    builder: (_, text, _) => text.isEmpty
        ? const SizedBox.shrink()
        : TextButton(
            onPressed: () => text.contains('失败') || text.contains('未保存')
                ? _flush()
                : saveDraft(discard: true),
            child: Text(text, style: const TextStyle(fontSize: 12)),
          ),
  );
}
