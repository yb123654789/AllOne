import 'package:allone/core/storage/storage_providers.dart';
import 'package:allone/features/settings/text_exporter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/mem_store.dart';

void main() {
  testWidgets('未访问模块也能导出任务、投入记录和日记', (tester) async {
    final store = MemStore();
    await store.write('quest/quests/q.json', {'id': 'q', 'title': '期末复习'});
    await store.writeList('quest/logs/q.json', [
      {'id': 'l', 'minutes': 25, 'note': '手写队列'},
    ]);
    await store.write('diary/entries/d.json', {'id': 'd', 'title': '一篇日记'});
    late WidgetRef ref;
    await tester.pumpWidget(ProviderScope(
      overrides: [jsonStoreProvider.overrideWith((_) async => store)],
      child: Consumer(builder: (_, current, _) {
        ref = current;
        return const SizedBox.shrink();
      }),
    ));
    final files = await TextExporter.buildFiles(ref);
    expect(files.length, 9);
    expect(files['08_quests.md'], contains('期末复习'));
    expect(files['08_quests.md'], contains('手写队列'));
    expect(files['01_diary.md'], contains('一篇日记'));
  });
}
