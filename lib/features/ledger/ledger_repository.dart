import '../../core/storage/edit_queue.dart';
import '../../core/storage/json_store.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/storage_providers.dart';
import 'ledger_models.dart';

/// 账户列表 Notifier
class AccountListNotifier extends AsyncNotifier<List<LedgerAccount>> {
  static const _dir = 'ledger/accounts';

  @override
  Future<List<LedgerAccount>> build() async {
    final store = await ref.watch(jsonStoreProvider.future);
    final list = await store.scanObjects(_dir, LedgerAccount.fromJson).toList();
    return list;
  }

  Future<void> saveAccount(LedgerAccount a) async {
    final store = await ref.read(jsonStoreProvider.future);
    await store.write('$_dir/${a.id}.json', a.toJson());
    ref.invalidateSelf();
  }

  /// 删除账户，**并一并删除该账户的全部流水文件**。
  ///
  /// 流水文件是扁平命名的 `ledger/transactions/<accountId>_<yyyy-MM>.json`，
  /// 而流水列表只加载「仍存在的账户」名下的文件（见 [TransactionListNotifier.build]）。
  /// 因此若只删账户文件、不删流水，
  /// 这些流水会变成**永远加载不出来、界面里也删不掉**的孤立文件
  /// （与删除条目遗留附件是同一类问题）。
  /// 界面上的确认弹窗已声明「相关流水也会一并删除」，这里必须真正落实。
  Future<void> deleteAccount(String id) async {
    final store = await ref.read(jsonStoreProvider.future);
    // 账户删除失败时保留所有关联流水。
    await store.delete('$_dir/$id.json');
    try {
      const dir = TransactionListNotifier._dir;
      for (final name in await store.listFiles(dir)) {
        if (_accountOf(name) == id) await store.delete('$dir/$name');
      }
    } finally {
      ref.invalidate(_monthTotals);
      ref.invalidateSelf();
    }
  }
}

/// 流水 Notifier：加载全部账户流水为平铺列表
class TransactionListNotifier extends AsyncNotifier<List<Transaction>> {
  final _queue = EditQueue();
  static const _dir = 'ledger/transactions';

  @override
  Future<List<Transaction>> build() async {
    final store = await ref.watch(jsonStoreProvider.future);
    final accounts = await ref.watch(accountListProvider.future);
    final all = <Transaction>[];
    final ids = accounts.map((a) => a.id).toSet();
    for (final name in await store.listFiles(_dir)) {
      if (!ids.contains(_accountOf(name))) continue;
      final month = await _readMonth(store, name);
      if (month != null) all.addAll(month.records);
    }
    all.sort((a, b) => b.date.compareTo(a.date));
    return all;
  }

  Future<void> addTransaction(Transaction t) => _queue.run(() async {
    final store = await ref.read(jsonStoreProvider.future);
    final month = t.date.length >= 7 ? t.date.substring(0, 7) : t.date;
    final path = '$_dir/${t.accountId}_$month.json';
    final existing = await store.readForEdit(path);
    if (existing != null && existing['records'] is! List) {
      throw const FormatException('账本损坏，已停止写入');
    }
    final records = existing == null
        ? <Transaction>[t]
        : [
            ...MonthlyRecords.fromJson(existing).records
                .where((r) => r.id != t.id),
            t,
          ];
    await store.write(
      path,
      MonthlyRecords(
        accountId: t.accountId,
        month: month,
        records: records,
      ).toJson(),
    );
    ref.read(_monthTotals).remove(path);
    ref.invalidate(ledgerPeriodProvider);
    ref.invalidateSelf();
  });

  Future<void> deleteTransaction(String id, String accountId, String date) =>
      _queue.run(() async {
        final store = await ref.read(jsonStoreProvider.future);
        final month = date.length >= 7 ? date.substring(0, 7) : date;
        final path = '$_dir/${accountId}_$month.json';
        final existing = await store.readForEdit(path);
        if (existing != null && existing['records'] is! List) {
          throw const FormatException('账本损坏，已停止写入');
        }
        if (existing == null) return;
        final m = MonthlyRecords.fromJson(existing);
        final remaining = m.records.where((r) => r.id != id).toList();
        if (remaining.isEmpty) {
          await store.delete(path);
        } else {
          await store.write(
            path,
            MonthlyRecords(
              accountId: accountId,
              month: month,
              records: remaining,
            ).toJson(),
          );
        }
        ref.read(_monthTotals).remove(path);
        ref.invalidate(ledgerPeriodProvider);
        ref.invalidateSelf();
      });
}

final accountListProvider =
    AsyncNotifierProvider<AccountListNotifier, List<LedgerAccount>>(
      AccountListNotifier.new,
    );
final transactionListProvider =
    AsyncNotifierProvider<TransactionListNotifier, List<Transaction>>(
      TransactionListNotifier.new,
    );

/// 记账设置 Notifier（计划支出 / 预算）
class LedgerSettingsNotifier extends AsyncNotifier<LedgerSettings> {
  static const _path = 'ledger/settings.json';

  @override
  Future<LedgerSettings> build() async {
    final store = await ref.watch(jsonStoreProvider.future);
    final json = await store.read(_path);
    return LedgerSettings.fromJson(json);
  }

  Future<void> setMonthlyBudget(double v) async {
    final store = await ref.read(jsonStoreProvider.future);
    await store.write(_path, LedgerSettings(monthlyBudget: v).toJson());
    ref.invalidateSelf();
  }
}

final ledgerSettingsProvider =
    AsyncNotifierProvider<LedgerSettingsNotifier, LedgerSettings>(
      LedgerSettingsNotifier.new,
    );

String? _accountOf(String name) =>
    RegExp(r'^(.+)_[0-9]{4}-[0-9]{2}\.json$').firstMatch(name)?.group(1);
Future<MonthlyRecords?> _readMonth(JsonStore store, String name) async {
  final json = await store.read('ledger/transactions/$name');
  if (json == null) return null;
  return MonthlyRecords.fromJson(json);
}

class LedgerPeriod {
  final records = <Transaction>[];
  final net = <String, double>{};
  final count = <String, int>{};
}

typedef _Total = ({double net, int count});
final _monthTotals = Provider<Map<String, _Total>>((ref) {
  ref.watch(jsonStoreProvider);
  return {};
});

/// 仅当前期间保留明细，其余月份只缓存净额和笔数。写入后按路径失效。
final ledgerPeriodProvider = FutureProvider.autoDispose
    .family<LedgerPeriod, String>((ref, period) async {
      final totals = ref.watch(_monthTotals);
      final accounts = ref.watch(accountListProvider.future);
      final store = await ref.watch(jsonStoreProvider.future);
      final ids = (await accounts).map((a) => a.id).toSet();
      final result = LedgerPeriod();
      for (final name in await store.listFiles('ledger/transactions')) {
        final id = _accountOf(name);
        if (id == null || !ids.contains(id)) continue;
        final path = 'ledger/transactions/$name';
        final visible = name.startsWith('${id}_$period');
        var total = totals[path];
        if (visible || total == null) {
          final month = await _readMonth(store, name);
          if (month == null) continue;
          if (visible) result.records.addAll(month.records);
          final net = month.records.fold<double>(
            0,
            (n, t) => n + (t.type == TxType.income ? t.amount : -t.amount),
          );
          total = totals[path] = (net: net, count: month.records.length);
        }
        result.net[id] = (result.net[id] ?? 0) + total.net;
        result.count[id] = (result.count[id] ?? 0) + total.count;
      }
      result.records.sort((a, b) => b.date.compareTo(a.date));
      return result;
    });
