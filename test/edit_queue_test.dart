import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:allone/core/storage/json_store.dart';
import 'package:allone/core/storage/storage_providers.dart';
import 'package:allone/features/habit/habit_repository.dart';
import 'package:allone/features/ledger/ledger_models.dart';
import 'package:allone/features/ledger/ledger_repository.dart';

void main() {
  late JsonStore store;
  late ProviderContainer scope;
  setUp(() async {
    store = JsonStore(await Directory.systemTemp.createTemp('allone_edits'));
    scope = ProviderContainer(
      overrides: [jsonStoreProvider.overrideWith((ref) async => store)],
    );
  });
  tearDown(() async {
    scope.dispose();
    await store.root.delete(recursive: true);
  });
  group('并发写入', () {
    test('同一天并发打卡，数量不丢失', () async {
      final n = scope.read(habitCheckinProvider.notifier);
      await Future.wait(List.generate(20, (_) => n.checkin('h', '2026-01-01')));
      expect((await store.read('habit/checkins/h.json'))!['2026-01-01'], 20);
    });
    test('同月追加与重复流水按 ID 合并', () async {
      final n = scope.read(transactionListProvider.notifier);
      await Future.wait(
        List.generate(
          16,
          (i) => n.addTransaction(
            Transaction(
              id: '${i % 12}',
              accountId: 'a',
              date: '2026-01-01',
              type: TxType.expense,
              amount: 1,
            ),
          ),
        ),
      );
      expect(
        (await store.read('ledger/transactions/a_2026-01.json'))!['records'],
        hasLength(12),
      );
    });
    test('损坏文件不会被当作空记录覆盖，修复后可再次打卡', () async {
      const path = 'habit/checkins/h.json';
      await store.writeText(path, '{');
      final n = scope.read(habitCheckinProvider.notifier);
      await expectLater(n.checkin('h', '2026-01-01'), throwsFormatException);
      expect(await store.readText(path), '{');
      await store.write(path, {});
      await n.checkin('h', '2026-01-01');
      expect((await store.read(path))!.length, 1);
    });
  });
}
