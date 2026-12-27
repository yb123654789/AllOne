import 'dart:io';

import 'package:allone/core/storage/record_index.dart';
import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('一万条索引，分页、中文子串、标签、引号与单行更新', () {
    final index = RecordIndex();
    addTearDown(index.close);
    final timer = Stopwatch()..start();
    for (var i = 0; i < 10000; i++) {
      index.put('d', '$i.json', {
        'title': '记录 $i',
        'pinned': i == 1,
        'createdAt': DateTime(
          2026,
          1,
          1,
        ).add(Duration(minutes: i)).toIso8601String(),
        'plainText': i == 9876 ? '今日傍晚散步 "ABC"' : '正文',
        'tags': ['日志'],
      });
    }
    final build = timer.elapsedMilliseconds;
    timer.reset();
    expect(index.query('d', limit: 40).first['title'], '记录 1');
    expect(index.query('d', limit: 40, offset: 40).length, 40);
    final page = timer.elapsedMicroseconds;
    timer.reset();
    expect(index.query('d', query: '傍晚散步').single['title'], '记录 9876');
    final lookup = timer.elapsedMicroseconds;
    expect(index.query('d', query: '晚散').length, 1);
    expect(index.query('d', query: '"abc"').length, 1);
    expect(index.query('d', query: '日志', limit: 2).length, 2);
    index.put('d', '9876.json', {'title': '替换'});
    expect(index.query('d', query: '傍晚散步'), isEmpty);
    index.put('d', '9876.json', null);
    expect(index.query('d', query: '替换'), isEmpty);
    // ignore: avoid_print
    print('AllOne index 10000 build_ms=$build page_us=$page query_us=$lookup');
  });
  test('整库切换时，已有存储实例不能继续返回旧索引', () async {
    final base = await Directory.systemTemp.createTemp();
    addTearDown(() => base.delete(recursive: true));
    final root = await Directory('${base.path}/data').create();
    final store = JsonStore(root);
    addTearDown(store.resetIndex);
    await store.write('d/1.json', {'title': '切换前'});
    expect((await store.indexed('d'))!.single['title'], '切换前');
    await DataTree(root).change((stage) async {
      await File('${stage.path}/d/1.json').writeAsString('{"title":"切换后"}');
    });
    expect((await store.indexed('d'))!.single['title'], '切换后');
  });

  test('写入和删除更新索引，外部修改后可重建', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final store = JsonStore(dir);
    addTearDown(store.resetIndex);
    await store.write('d/1.json', {'title': '旧'});
    expect((await store.indexed('d'))!.single['title'], '旧');
    await store.write('d/1.json', {'title': '新'});
    expect((await store.indexed('d'))!.single['title'], '新');
    await File('${dir.path}/d/1.json').writeAsString('{"title":"外部"}');
    store.resetIndex();
    expect((await store.indexed('d'))!.single['title'], '外部');
    await store.delete('d/1.json');
    expect(await store.indexed('d'), isEmpty);
  });
}
