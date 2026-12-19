import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../storage/atomic_file.dart';
import '../storage/data_tree.dart';
import '../storage/vault.dart';
import 'backup_service.dart';

typedef Clock = Map<String, int>;
typedef Resolver = Future<bool?> Function(
  String path,
  bool localDeleted,
  bool incomingDeleted,
);

class Revision {
  final String? hash;
  final Clock clock;
  Revision(this.hash, this.clock);
  Revision.parse(Map data)
    : hash = data['hash'] as String?,
      clock = Map<String, int>.from(data['clock'] as Map) {
    if (clock.isEmpty || clock.values.any((n) => n <= 0)) {
      throw const FormatException('无效同步版本');
    }
  }
  Map<String, dynamic> toJson() => {'hash': hash, 'clock': clock};
  bool covers(Revision other) =>
      other.clock.entries.every((e) => (clock[e.key] ?? 0) >= e.value);
  Revision change(String id, String? value) =>
      Revision(value, {...clock, id: (clock[id] ?? 0) + 1});
  Revision merge(Revision other, String? value) => Revision(value, {
    ...clock,
    for (final e in other.clock.entries)
      if (e.value > (clock[e.key] ?? 0)) e.key: e.value,
  });
}

class _State {
  final String id;
  final Map<String, Revision> entries;
  _State(this.id, this.entries);
  List<int> encode() =>
      utf8.encode(jsonEncode({'version': 1, 'id': id, 'entries': entries}));
}

/// 每次显式导出、合并时才扫描。包内沿用源设备的加密格式，写回时使用本机口令。
class SyncService {
  static const manifest = '.sync/state.json';
  final Directory root;
  final Vault vault;
  SyncService(this.root, this.vault);

  static bool eligible(String name) =>
      const {
        'diary',
        'notes',
        'todo',
        'habit',
        'quest',
        'schedule',
        'ledger',
        'calendar',
      }.contains(name.split('/').first) &&
      name.contains('/') &&
      !BackupService.isBackupTempArtifact(name);

  static Future<String> _hash(Vault key, File f, String name) async =>
      (await sha256.bind(key.open(f, name)).first).toString();

  Future<_State> _read({bool local = false}) async {
    final file = File(p.join(root.path, manifest));
    if (local && !await file.exists()) return _State(const Uuid().v4(), {});
    final data = jsonDecode(
      await vault.open(file, manifest).transform(utf8.decoder).join(),
    );
    if (data['version'] != 1) throw const FormatException('同步版本不支持');
    final state = _State(data['id'] as String, {});
    final seen = <String>{};
    for (final e in (data['entries'] as Map).entries) {
      final path = DataTree.safeName(e.key as String);
      if (path != e.key || !eligible(path) || !seen.add(path.toLowerCase())) {
        throw const FormatException('同步文件路径冲突');
      }
      state.entries[path] = Revision.parse(e.value as Map);
    }
    return state;
  }

  Future<_State> _scan() async {
    final state = await _read(local: true);
    final seen = <String>{};
    void record(String path, String? hash) {
      final old = state.entries[path] ?? Revision(null, {});
      if (old.hash != hash) state.entries[path] = old.change(state.id, hash);
    }

    await for (final f in root.list(recursive: true, followLinks: false)) {
      if (f is! File) continue;
      final path = Vault.relative(f, root);
      if (!eligible(path)) continue;
      seen.add(path);
      record(path, await _hash(vault, f, path));
    }
    for (final path in state.entries.keys.toList()) {
      if (!seen.contains(path)) record(path, null);
    }
    return state;
  }

  Future<void> _save(Directory dir, _State state) => writeAtomic(
    File(p.join(dir.path, manifest)),
    (tmp) => vault.seal(Stream.value(state.encode()), tmp, manifest),
  );

  Future<String> export() async {
    final start = DataTree.revision;
    final state = await _scan();
    if (start != DataTree.revision) throw StateError('请暂停编辑后重试');
    await _save(root, state);
    if (start != DataTree.revision) throw StateError('请暂停编辑后重试');
    return BackupService.exportBackup(
      source: root,
      output: File(
        p.join(root.parent.path, 'AllOne_sync_${const Uuid().v4()}.zip'),
      ),
      include: (path) =>
          path == manifest || path == Vault.marker || eligible(path),
    );
  }

  Future<void> import(String zip, String password, Resolver choose) async {
    final inbox = await root.parent.createTemp('.sync-in-');
    try {
      await BackupService.unpack(zip, inbox);
      await merge(
        SyncService(inbox, await Vault.unlock(inbox, password)),
        choose,
      );
    } finally {
      await inbox.delete(recursive: true);
    }
  }

  Future<void> merge(SyncService remote, Resolver choose) async {
    final start = DataTree.revision;
    final incoming = await remote._read();
    final local = await _scan();
    if (incoming.id == local.id) throw const FormatException('请选择另一台设备的同步包');
    final original = Map<String, Revision>.of(local.entries);
    final changes = <String, Revision>{};
    final names = {for (final n in local.entries.keys) n.toLowerCase(): n};
    for (final item in incoming.entries.entries) {
      final name = item.key;
      if ((names[name.toLowerCase()] ?? name) != name) {
        throw const FormatException('两端文件名大小写冲突');
      }
      final next = item.value;
      final src = File(p.join(remote.root.path, name));
      if (next.hash != null &&
          await _hash(remote.vault, src, name) != next.hash) {
        throw const FormatException('同步包内容未通过校验');
      }
      final old = local.entries[name];
      if (old == null || (!old.covers(next) && next.covers(old))) {
        local.entries[name] = next;
        if (old?.hash != next.hash) changes[name] = next;
      } else if (!old.covers(next)) {
        if (old.hash == next.hash) {
          local.entries[name] = old.merge(next, next.hash);
          continue;
        }
        final use = await choose(name, old.hash == null, next.hash == null);
        if (use == null) throw const FormatException('已取消，本机数据未更改');
        final hash = use ? next.hash : old.hash;
        local.entries[name] = old.merge(next, hash).change(local.id, hash);
        if (use) changes[name] = next;
      }
    }
    // 一端删除整篇、另一端继续编辑时，保留所选正文仍然引用的内嵌附件。
    final references = <String, Set<String>>{};
    for (final name in local.entries.keys.toList()) {
      final cut = name.lastIndexOf('/media/');
      if (cut < 0 || local.entries[name]!.hash != null) continue;
      final owner = '${name.substring(0, cut)}.json';
      if (local.entries[owner]?.hash == null) continue;
      if (!references.containsKey(owner)) {
        final side = changes.containsKey(owner) ? remote : this;
        final input = File(p.join(side.root.path, owner));
        final json = jsonDecode(
          await side.vault.open(input, owner).transform(utf8.decoder).join(),
        );
        final files = <String>{};
        void collect(Object? value) {
          if (value is Map) {
            if (value['file'] is String) files.add(value['file'] as String);
            for (final child in value.values) {
              collect(child);
            }
          } else if (value is List) {
            for (final child in value) {
              collect(child);
            }
          }
        }
        collect(json);
        references[owner] = files;
      }
      if (!references[owner]!.contains(p.posix.basename(name))) continue;
      final revision = original[name]?.hash != null ? original[name] : incoming.entries[name];
      if (revision == null || revision.hash == null) {
        throw const FormatException('所选记录缺少附件，请先从备份中找回原件');
      }
      final keep = local.entries[name]!.merge(revision, revision.hash).change(local.id, revision.hash);
      local.entries[name] = keep;
      if (original[name]?.hash != null) {
        changes.remove(name);
      } else {
        changes[name] = keep;
      }
    }
    void check() {
      if (start != DataTree.revision) throw StateError('本机数据已变更，请重试');
    }

    check();
    if (changes.isEmpty) {
      await _save(root, local);
      return;
    }
    final tree = DataTree(root);
    await tree.checkpoint();
    check();
    await tree.change((dir) async {
      check();
      for (final e in changes.entries) {
        final dst = File(p.join(dir.path, e.key));
        if (e.value.hash == null) {
          if (await dst.exists()) await dst.delete();
        } else {
          await BackupService.transfer(
            File(p.join(remote.root.path, e.key)),
            dst,
            e.key,
            remote.vault,
            vault,
          );
        }
      }
      await _save(dir, local);
    });
  }
}
