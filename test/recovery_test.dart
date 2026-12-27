import 'dart:convert';
import 'dart:io';

import 'package:allone/core/storage/vault.dart';

import 'package:allone/core/backup/recovery.dart';
import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('明文旧副本逐份加密，恢复口令与附件可用，当前记录不受影响', () async {
    final base = await Directory.systemTemp.createTemp();
    addTearDown(() async {
      Vault.home = null;
      Vault.current = null;
      await base.delete(recursive: true);
    });
    final root = await Directory(p.join(base.path, 'data')).create();
    final store = JsonStore(root);
    final recovery = Recovery(root);
    const path = 'diary/entries/a.json';
    const media = 'diary/entries/a/media/photo.jpg.tmp';
    const pass = 'recovery-test-only';
    await store.write(path, {'id': 'a', 'title': '之前的日记'});
    await store.writeText(media, '照片样本');
    final point = await recovery.tree.checkpoint();
    await expectLater(recovery.protect([point]), throwsFormatException);
    await store.write(path, {'id': 'a', 'title': '当前日记'});
    final vault = await Vault.derive(pass, Vault.random(16));
    await Vault.convertTree(root, vault);
    await expectLater(recovery.protect([base]), throwsFormatException);
    await recovery.protect([point]);
    expect(Vault.home, same(root));
    expect(Vault.current, same(vault));
    expect(await Vault.isEncrypted(point), isTrue);
    final file = File(p.join(point.path, path));
    final originalHash = await DataTree.hash(file);
    expect(utf8.decode(await file.readAsBytes(), allowMalformed: true),
        isNot(contains('之前的日记')));
    await recovery.protect([point]);
    expect(await DataTree.hash(file), originalHash);
    await expectLater(recovery.restore(point, password: 'wrong-test-pass'),
        throwsA(anything));
    expect((await store.read(path))!['title'], '当前日记');
    expect(await recovery.points(), hasLength(1));
    await recovery.restore(point, password: pass);
    expect((await store.read(path))!['title'], '之前的日记');
    expect(await store.readText(media), '照片样本');
    expect(await recovery.points(), hasLength(2));
    expect(await Vault.isEncrypted(root), isTrue);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('恢复点加密切换中断，重新列出时找回原副本', () async {
    final base = await Directory.systemTemp.createTemp();
    addTearDown(() => base.delete(recursive: true));
    final root = await Directory(p.join(base.path, 'data')).create();
    final recovery = Recovery(root);
    await JsonStore(root).write('diary/entries/a.json', {'id': 'a'});
    final point = await recovery.tree.checkpoint();
    final tree = DataTree(point);
    await point.rename(tree.previous.path);
    await tree.stage.create();
    expect((await recovery.points()).single.path, point.path);
    expect(await tree.stage.exists(), isFalse);
    expect((await JsonStore(point).read('diary/entries/a.json'))!['id'], 'a');
  });


  test('旧版恢复点回滚时先保存当前版本，空目录和临时目录不替换原件', () async {
    final parent = await Directory.systemTemp.createTemp();
    addTearDown(() => parent.delete(recursive: true));
    final root = await Directory(p.join(parent.path, 'data')).create();
    final store = JsonStore(root);
    final tree = DataTree(root);
    final recovery = Recovery(root);
    const path = 'diary/entries/a.json';
    await store.write(path, {'id':'a','n': 1});
    await tree.prepare();
    await store.write(path, {'id':'a','n': 2});
    await tree.recovery.createTemp('.partial-');
    final point = (await recovery.points()).single;
    await recovery.restore(point);
    expect((await store.read(path))!['n'], 1);
    await tree.prepare();
    expect(await recovery.points(), hasLength(2));
    final current = (await recovery.points()).firstWhere((d) => d.path != point.path);
    await recovery.restore(current);
    expect((await store.read(path))!['n'], 2);
    await expectLater(recovery.restore(parent), throwsFormatException);
    expect((await store.read(path))!['n'], 2);
  });
}
