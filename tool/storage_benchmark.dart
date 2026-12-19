import 'dart:convert';
import 'dart:io';

import 'package:allone/core/storage/data_tree.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 仅使用临时目录。比较按批扫描与缓存查询，冷建库单独计时。
class _Probe extends JsonStore {
  _Probe(super.root);
  int reads = 0;
  int writes = 0;

  @override
  Future<Map<String, dynamic>?> read(String relativePath) {
    reads++;
    return super.read(relativePath);
  }

  @override
  Future<void> write(String relativePath, Map<String, dynamic> json) {
    writes++;
    return super.write(relativePath, json);
  }
}

void main() {
  test('一万条原始 JSON 与 32 MiB 附件的扫描、索引、更新及重建', () async {
    final root = await Directory.systemTemp.createTemp('allone-bench-');
    final store = _Probe(root);
    addTearDown(() async {
      store.resetIndex();
      await root.delete(recursive: true);
    });
    const dir = 'diary/entries';
    const query = '山路晚霞';
    final base = DateTime.utc(2026);
    Map<String, dynamic> row(int n) => {
      'id': '$n',
      'title': '记录 $n',
      'plainText': n % 500 == 0 ? query : '今天读了三页书，散步三公里。',
      'createdAt': base.add(Duration(minutes: n)).toIso8601String(),
      'tags': ['生活', '学习'],
    };
    await Directory(p.join(root.path, dir)).create(recursive: true);
    for (var n = 0; n < 10000; n++) {
      File(p.join(root.path, dir, '$n.json')).writeAsStringSync(jsonEncode(row(n)));
    }
    final media = File(p.join(root.path, dir, '0', 'media', 'sample.bin'));
    media.parent.createSync(recursive: true);
    final writer = media.openWrite();
    final block = List<int>.filled(1024 * 1024, 37);
    for (var i = 0; i < 32; i++) {
      writer.add(block);
    }
    await writer.close();
    final before = await DataTree.hash(media);
    final metrics = <String, dynamic>{'os': Platform.operatingSystem};
    final watch = Stopwatch();
    Future<T> measure<T>(String label, Future<T> Function() task) async {
      store.reads = store.writes = 0;
      watch.reset();
      watch.start();
      final value = await task();
      watch.stop();
      metrics[label] = [watch.elapsedMicroseconds, store.reads, store.writes];
      return value;
    }
    final scan = await measure('scan_page', () async {
      final list = await store.scanObjects(dir, (j) => j).toList();
      list.sort((a, b) => (b['createdAt'] as String).compareTo(a['createdAt'] as String));
      return list.take(40).map((e) => e['id']).toList();
    });
    final expected = await measure('scan_search', () => store
        .scanObjects(dir, (j) => j)
        .where((j) => j['plainText'] == query)
        .map((j) => j['id'])
        .toSet());
    await measure('save_no_index', () => store.write('$dir/2.json', row(2)));
    final cold = await measure('cold_page', () => store.indexed(dir, limit: 40));
    expect(cold!.map((j) => j['id']), scan);
    final page = await measure('warm_page', () => store.indexed(dir, limit: 40));
    expect(page, cold);
    final matches = await measure('indexed_search', () => store.indexed(dir, query: query));
    expect(matches!.map((j) => j['id']).toSet(), expected);
    await measure('save_indexed', () => store.write('$dir/2.json', {...row(2), 'plainText': query}));
    final changed = await store.indexed(dir, query: query);
    expect(changed!.length, expected.length + 1);
    store.resetIndex();
    final rebuilt = await measure('rebuild', () => store.indexed(dir, query: query));
    expect(rebuilt, changed);
    expect(await DataTree.hash(media), before);
    metrics['peak_rss_bytes'] = ProcessInfo.maxRss;
    // ignore: avoid_print
    print('AllOne benchmark ${jsonEncode(metrics)}');
  }, timeout: const Timeout(Duration(minutes: 8)));
}
