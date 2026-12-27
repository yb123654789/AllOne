import 'dart:io';

import 'package:allone/core/backup/recovery.dart';
import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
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
