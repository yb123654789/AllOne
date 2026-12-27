import '../../core/storage/edit_queue.dart';
import '../../core/storage/data_tree.dart';
import '../../core/storage/json_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/common.dart';
import '../../core/storage/storage_providers.dart';
import 'calendar_models.dart';
import 'holiday_data.dart';
import 'special_day_lifecycle.dart';

/// 特殊日子列表 Notifier
class SpecialDayListNotifier extends AsyncNotifier<List<SpecialDay>> {
  static const _path = 'calendar/special_days.json';

  static final _edits = EditQueue();

  static Future<List<SpecialDay>> _read(JsonStore store) async {
    final json = await store.readForEdit(_path);
    if (json == null) return [];
    final raw = json['specialDays'];
    if (raw is! List) throw const FormatException('特殊日子列表损坏，已保留原件');
    final seen = <String>{};
    final list = <SpecialDay>[];
    for (final row in raw) {
      if (row is! Map<String, dynamic> ||
          row['id'] is! String || (row['id'] as String).isEmpty ||
          !seen.add(row['id'] as String) || row['date'] is! String ||
          DateTime.tryParse(row['date'] as String) == null) {
        throw const FormatException('特殊日子记录异常，已保留原件');
      }
      try {
        list.add(SpecialDay.fromJson(row));
      } on TypeError {
        throw const FormatException('特殊日子字段异常，已保留原件');
      }
    }
    return list..sort((a, b) => a.date.compareTo(b.date));
  }

  @override
  Future<List<SpecialDay>> build() async =>
      _read(await ref.watch(jsonStoreProvider.future));

  // 所有入口共享一条队列。每次轮到自己才读磁盘，避免从旧快照覆盖前一次修改。
  Future<void> _edit(List<SpecialDay> Function(List<SpecialDay>) change) =>
      _edits.run(() async {
        final store = await ref.read(jsonStoreProvider.future);
        final generation = DataTree.generation;
        final current = await _read(store);
        final next = change(current);
        if (identical(next, current)) return;
        if (generation != DataTree.generation) {
          throw StateError('数据已切换，请重试');
        }
        final sorted = [...next]..sort((a, b) => a.date.compareTo(b.date));
        await store.write(_path, {
          'specialDays': sorted.map((e) => e.toJson()).toList(),
        });
        ref.invalidateSelf();
      });

  Future<void> save(SpecialDay d) async {
    await _edit((rows) => [...rows.where((e) => e.id != d.id), d]);
  }

  Future<void> delete(String id) async {
    await _edit((rows) => SpecialDayLifecycle.remove(rows, id));
  }

  Future<int> archiveExpired(List<String> ids, {String? today}) async {
    if (ids.isEmpty) return 0;
    var count = 0;
    await _edit((rows) {
      // 等待确认期间用户可能已修改日期，轮到本次操作时重新判断。
      final date = today ?? AppTime.dateOnly(DateTime.now());
      final wanted = ids.toSet();
      final selected = SpecialDayLifecycle.expiredOneOffs(rows, date)
          .where((e) => wanted.contains(e.id))
          .map((e) => e.id)
          .toList();
      count = selected.length;
      return count == 0 ? rows : SpecialDayLifecycle.archive(rows, selected, date);
    });
    return count;
  }

  Future<void> restore(String id) async {
    await _edit((rows) => SpecialDayLifecycle.restore(rows, id));
  }

  Future<int> purgeAll() async {
    var count = 0;
    await _edit((rows) {
      final trashed = SpecialDayLifecycle.trashed(rows);
      count = trashed.length;
      return count == 0 ? rows : SpecialDayLifecycle.removeAll(
          rows, trashed.map((e) => e.id));
    });
    return count;
  }

  Future<int> advanceRecurring({String? today}) async {
    var count = 0;
    await _edit((rows) {
      final next = SpecialDayLifecycle.advanceRecurring(
          rows, today ?? AppTime.dateOnly(DateTime.now()));
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].date != next[i].date) count++;
      }
      return count == 0 ? rows : next;
    });
    return count;
  }

  Future<List<SpecialDay>> pendingArchive({String? today}) async {
    final current = await _read(await ref.read(jsonStoreProvider.future));
    return SpecialDayLifecycle.expiredOneOffs(
        current, today ?? AppTime.dateOnly(DateTime.now()));
  }
}

final specialDayListProvider =
    AsyncNotifierProvider<SpecialDayListNotifier, List<SpecialDay>>(
      SpecialDayListNotifier.new,
    );

/// 内置法定节假日 / 传统节日（按年份动态生成，不落盘）。
class HolidayListNotifier extends FamilyAsyncNotifier<List<SpecialDay>, int> {
  @override
  Future<List<SpecialDay>> build(int arg) async {
    return HolidayProvider.builtInHolidaysForYear(arg);
  }
}

final holidayListProvider =
    AsyncNotifierProvider.family<HolidayListNotifier, List<SpecialDay>, int>(
      HolidayListNotifier.new,
    );
