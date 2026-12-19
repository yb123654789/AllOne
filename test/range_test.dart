import 'dart:io';

import 'package:allone/core/storage/json_store.dart';
import 'package:allone/core/storage/space.dart';
import 'package:allone/core/storage/storage_providers.dart';
import 'package:allone/features/ledger/ledger_models.dart';
import 'package:allone/features/ledger/ledger_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/mem_store.dart';

void main() {
  test('日期范围包含两端，覆盖写入后重新查询', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final store = JsonStore(root);
    addTearDown(store.resetIndex);
    await store.write('h/a.json', {
      '2026-11-30': 1,
      '2026-12-01': 2,
      '2026-12-02': -1,
    });
    expect((await store.dates('h', '2026-11-30', '2026-12-01'))['a.json'], {
      '2026-11-30': 1,
      '2026-12-01': 2,
    });
    await store.write('h/a.json', {'2026-12-01': 3});
    expect((await store.dates('h', '2026-11-30', '2026-12-01'))['a.json'], {
      '2026-12-01': 3,
    });
  });
  test('月度明细不改变历史余额，不混入前缀相似的其他账户', () async {
    final store = MemStore();
    final c = ProviderContainer(
      overrides: [jsonStoreProvider.overrideWith((_) async => store)],
    );
    addTearDown(c.dispose);
    for (final id in ['a', 'a_b']) {
      await store.write(
        'ledger/accounts/$id.json',
        LedgerAccount(id: id).toJson(),
      );
      for (final month in ['2025-12', '2026-10', '2026-11']) {
        await store.write(
          'ledger/transactions/${id}_$month.json',
          MonthlyRecords(
            accountId: id,
            month: month,
            records: [
              Transaction(
                id: month,
                accountId: id,
                date: '$month-02',
                type: TxType.income,
                amount: 3,
              ),
            ],
          ).toJson(),
        );
      }
    }
    final sub = c.listen(ledgerPeriodProvider('2026-11'), (_, _) {});
    addTearDown(sub.close);
    final data = await c.read(ledgerPeriodProvider('2026-11').future);
    expect(data.records.length, 2);
    expect(data.net['a'], 9);
    expect(data.count['a_b'], 3);
    await c.read(accountListProvider.notifier).deleteAccount('a');
    expect((await store.listFiles('ledger/transactions')).length, 3);
    expect(
      (await c.read(ledgerPeriodProvider('2026-11').future))
          .records
          .single
          .accountId,
      'a_b',
    );
  });
  test('空间不足时提前停止', () {
    expect(() => Space.compare(4096, 4097), throwsFormatException);
  });
}
