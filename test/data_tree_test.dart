import 'dart:io';
import 'dart:convert';

import 'package:archive/archive_io.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/vault.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:allone/core/backup/backup_service.dart';

void main() {
  late Directory tmp, root;
  late DataTree tree;
  late JsonStore store;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('allone-switch');
    root = await Directory(p.join(tmp.path, 'data')).create();
    tree = DataTree(root);
    store = JsonStore(root);
    await store.write('diary/a.json', {'title': '测试日记'});
  });
  tearDown(() async {
    Vault.current = null;
    Vault.home = null;
    await tmp.delete(recursive: true);
  });
  group('升级与恢复', () {
    test('旧版首次升级创建一个恢复点，中断后自动找回旧目录', () async {
      await tree.prepare();
      await tree.prepare();
      expect(await tree.recovery.list().length, 1);
      await root.rename(tree.previous.path);
      await tree.prepare();
      expect((await store.read('diary/a.json'))!['title'], '测试日记');
    });
    test('重复更新只复用逐文件验过的副本，等长修改和删除都会新建', () async {
      final first = await tree.checkpointForUpdate();
      expect((await tree.checkpointForUpdate()).path, first.path);
      await store.write('diary/a.json', {'title': '另一日记'});
      final second = await tree.checkpointForUpdate();
      expect(second.path, isNot(first.path));
      await store.delete('diary/a.json');
      final third = await tree.checkpointForUpdate();
      expect(third.path, isNot(second.path));
      expect(await tree.recoveryPoints(), hasLength(3));
      expect((await JsonStore(first).read('diary/a.json'))!['title'], '测试日记');
    });

    test('最新恢复点内容损坏则重新创建，不能按文件长度复用', () async {
      final first = await tree.checkpointForUpdate();
      await JsonStore(first).write('diary/a.json', {'title': '坏的日记'});
      final fresh = await tree.checkpointForUpdate();
      expect(fresh.path, isNot(first.path));
      expect((await JsonStore(fresh).read('diary/a.json'))!['title'], '测试日记');
    });

    test('第二份记录损坏，第一份也不应替换', () async {
      final a = Archive()
        ..addFile(ArchiveFile.string('diary/a.json', '{}'))
        ..addFile(ArchiveFile.string('diary/b.json', '{'));
      final zip = await File(p.join(tmp.path, 'data.zip'))
          .writeAsBytes(ZipEncoder().encode(a)!);
      await expectLater(
        BackupService.restoreFromZip(zip.path, destination: root),
        throwsFormatException,
      );
      expect((await store.read('diary/a.json'))!['title'], '测试日记');
    });
    test('非法路径不能越过暂存区', () {
      for (final s in [
        '../data',
        'x/../bad',
        '/abs',
        'C:/data',
        'NUL.txt',
        'x.:y',
      ]) {
        expect(() => DataTree.safeName(s), throwsFormatException);
      }
    });
    test('连续两次导出路径不同，恢复未包含的附件仍在', () async {
      final first = await BackupService.exportBackup(source: root);
      final second = await BackupService.exportBackup(source: root);
      expect(first, isNot(second));
      await store.writeText('diary/media/new.txt', '新附件');
      await store.write('diary/a.json', {});
      await BackupService.restoreFromZip(first, destination: root);
      expect(await store.readText('diary/media/new.txt'), '新附件');
      expect((await store.read('diary/a.json'))!['title'], '测试日记');
    });
    test('本地加密转换、错误密钥、截断和解密', () async {
      final vault = Vault(SecretKey(Vault.random(32)), Vault.random(16));
      final wrong = Vault(SecretKey(Vault.random(32)), Vault.random(16));
      await store.writeBytes('diary/media/a.bin', List.filled(100000, 12));
      await Vault.convertTree(root, vault);
      final file = File(p.join(root.path, 'diary', 'a.json'));
      expect(
        utf8.decode(await file.readAsBytes(), allowMalformed: true),
        isNot(contains('测试日记')),
      );
      await expectLater(
        wrong.open(file, 'diary/a.json').drain<void>(),
        throwsA(anything),
      );
      expect((await store.read('diary/a.json'))!['title'], '测试日记');
      final bad = File(p.join(tmp.path, 'bad'));
      final bytes = await file.readAsBytes();
      await bad.writeAsBytes(bytes.sublist(0, bytes.length - 2));
      await expectLater(
        vault.open(bad, 'diary/a.json').drain<void>(),
        throwsFormatException,
      );
      await Vault.convertTree(root, null);
      expect(await file.readAsString(), contains('测试日记'));
    });
  });
}
