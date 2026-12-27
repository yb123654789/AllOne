import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../storage/data_tree.dart';
import '../storage/space.dart';
import '../storage/vault.dart';
import 'backup_service.dart';

/// 恢复时保留当前软件版本与当前口令，旧版明文也可恢复到加密库中。
class Recovery {
  final DataTree tree;

  Recovery(Directory root) : tree = DataTree(root);

  Future<List<Directory>> points() => tree.recoveryPoints();

  /// 只处理本次明确选择的旧副本。一个完成后才开始下一个，失败时可重试。
  Future<void> protect(List<Directory> selected) async {
    final vault = Vault.current;
    if (vault == null || Vault.home?.path != tree.root.path ||
        !await Vault.isEncrypted(tree.root)) {
      throw const FormatException('请先开启并解锁本地加密');
    }
    final allowed = (await points()).map((d) => d.path).toSet();
    if (selected.any((d) => !allowed.contains(d.path))) {
      throw const FormatException('找不到此恢复点');
    }
    for (final dir in selected) {
      if (await Vault.isEncrypted(dir)) continue;
      await Vault.protectPoint(dir, vault);
    }
  }

  static DateTime created(Directory point) {
    final stamp = int.parse(p.basename(point.path).split('-')[1]);
    return DateTime.fromMillisecondsSinceEpoch(stamp);
  }

  Future<void> restore(Directory point, {String? password}) async {
    final expected = DataTree.revision;
    if (!(await points()).any((d) => d.path == point.path)) {
      throw const FormatException('找不到此恢复点');
    }
    final source = await Vault.isEncrypted(point) ? await Vault.unlock(point, password ?? '') : null;
    final target = Vault.home?.path == tree.root.path ? Vault.current : null;
    if (target == null && await Vault.isEncrypted(tree.root)) {
      throw const FormatException('请先解锁本地数据');
    }
    final marker = File(p.join(point.path, '.schema'));
    if (await marker.exists() && jsonDecode(await marker.readAsString())['version'] != DataTree.schema) {
      throw const FormatException('恢复点的数据版本不兼容');
    }
    await Space.check(tree.root, await Space.size(tree.root) + await Space.size(point));
    await tree.change((stage) async {
      if (DataTree.revision != expected) throw StateError('数据已变化，请重试');
      var count = 0;
      await for (final entry in point.list(recursive: true, followLinks: false)) {
        if (entry is Link) throw const FormatException('恢复点中存在链接');
        if (entry is! File) continue;
        final name = Vault.relative(entry, point);
        if (name == Vault.marker || name == '.schema' || name.startsWith('.sync/') ||
            BackupService.isBackupTempArtifact(name)) {
          continue;
        }
        await BackupService.transfer(entry, File(p.join(stage.path, name)), name, source, target);
        count++;
      }
      if (count == 0) throw const FormatException('恢复点为空，未替换数据');
      if (target != null) await target.descriptor(stage);
      await File(p.join(stage.path, '.schema')).writeAsString(
        jsonEncode({'version': DataTree.schema}), flush: true,
      );
    }, preserve: false, saveOriginal: true);
  }
}
