import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app.dart';
import 'core/backup/data_actions.dart';
import 'core/storage/app_paths.dart';
import 'core/storage/data_tree.dart';
import 'core/storage/vault.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  runApp(const MaterialApp(debugShowCheckedModeBanner: false, home: _Start()));
}

/// 先恢复中断的目录切换并核验数据版本，再允许业务页面读写。
class _Start extends StatefulWidget {
  const _Start();
  @override
  State<_Start> createState() => _StartState();
}

class _StartState extends State<_Start> {
  String? error;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _prepare());
  }

  Future<void> _prepare() async {
    setState(() => error = null);
    try {
      final root = Directory(
        p.join(
          (await getApplicationDocumentsDirectory()).path,
          AppPaths.dataDirName,
        ),
      );
      await DataTree(root).prepare();
      Vault.home = root;
      final temp = await Vault.temp();
      await temp.delete(recursive: true);
      if (await Vault.isEncrypted(root)) {
        if (!mounted) return;
        final pass = await askPassword(context, '解锁 AllOne');
        if (pass == null) throw const FormatException('数据仍处于锁定状态');
        Vault.current = await Vault.unlock(root, pass);
      }
      runApp(const ProviderScope(child: AllOneApp()));
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is FormatException
              ? e.message
              : '暂时无法加载数据，请检查口令、可用空间与文件权限。请勿卸载。',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('AllOne', style: Theme.of(context).textTheme.headlineLarge),
            const SizedBox(height: 24),
            if (error == null) ...[
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              const Text('正在检查数据，首次升级将创建恢复点…'),
            ] else ...[
              Text(error!),
              FilledButton(onPressed: _prepare, child: const Text('重试')),
            ],
          ],
        ),
      ),
    ),
  );
}
