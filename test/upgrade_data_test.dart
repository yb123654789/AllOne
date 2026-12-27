import 'dart:convert';
import 'dart:io';

import 'package:allone/core/backup/backup_service.dart';
import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:allone/core/storage/vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('八模块、偏好、排序与附件原样升级，口令错误不落盘，换机恢复逐文件对比', () async {
    final base = await Directory.systemTemp.createTemp('allone-upgrade-');
    addTearDown(() async {
      Vault.home = null;
      Vault.current = null;
      await base.delete(recursive: true);
    });
    final source = await Directory(p.join(base.path, 'original')).create();
    final target = await Directory(p.join(base.path, 'new')).create();
    final store = JsonStore(source);
    final tree = DataTree(source);
    const paths = [
      'diary/entries/one.json', 'notes/topics/t/entries/one.json',
      'habit/habits/one.json', 'todo/items/one.json', 'quest/quests/one.json',
      'schedule/courses/one.json',
      'ledger/accounts/one.json', 'settings/ui.json', 'drafts/diary/new.json',
    ];
    for (final path in paths) {
      await store.write(path, {
        'id': 'one', 'title': '样本记录', 'order': 4,
        'tags': ['学习', '生活'], 'pinned': true,
      });
    }
    const calendar = 'calendar/special_days.json';
    await store.write(calendar, {
      'specialDays': [
        {'id': 'exam', 'name': '考试', 'date': '2026-12-29', 'repeatYearly': false},
      ],
    });
    const media = 'diary/entries/one/media/data.bin';
    await store.writeBytes(media, List.generate(2 * 1024 * 1024 + 9, (i) => i % 251));
    final digests = <String, String>{};
    for (final path in [...paths, calendar, media]) {
      digests[path] = await DataTree.hash(File(p.join(source.path, path)));
    }
    Future<void> compare(Directory root) async {
      for (final entry in digests.entries) {
        expect(await DataTree.hash(File(p.join(root.path, entry.key))), entry.value);
      }
    }
    await tree.prepare();
    await tree.prepare();
    await compare(source);
    await compare(await tree.recovery.list().cast<Directory>().single);
    const password = 'only-for-fixtures-123';
    final vault = await Vault.derive(password, Vault.random(16));
    await Vault.convertTree(source, vault);
    final zip = await BackupService.exportBackup(source: source);
    expect(utf8.decode(await File(p.join(source.path, paths.first)).readAsBytes(), allowMalformed: true),
        isNot(contains('样本记录')));
    await expectLater(
      BackupService.restoreFromZip(zip, destination: target, password: 'incorrect-fixture'),
      throwsA(anything),
    );
    expect(await target.list().isEmpty, isTrue);
    await BackupService.restoreFromZip(zip, destination: target, password: password);
    await compare(target);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
