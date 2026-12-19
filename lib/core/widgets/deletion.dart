import 'package:flutter/material.dart';

/// 主记录删除失败时留在原页，关联文件清理失败时也可安全重试。
Future<bool> tryDelete(BuildContext context, Future<void> Function() operation) async {
  while (context.mounted) {
    try {
      await operation();
      return true;
    } catch (error) {
      debugPrint('AllOne delete: ${error.runtimeType}');
      if (!context.mounted) return false;
      final retry = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('删除未完成'),
          content: const Text('部分文件可能正在使用。请关闭占用文件的应用后重试。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('重试'),
            ),
          ],
        ),
      );
      if (retry != true) return false;
    }
  }
  return false;
}
