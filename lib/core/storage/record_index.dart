import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

/// 仅进程内使用。加密库和普通库都不会在磁盘留下正文索引或 WAL。
class RecordIndex {
  final Database _db = sqlite3.openInMemory();
  final _loaded = <String>{};
  bool _fts = false;
  bool _closed = false;
  RecordIndex() {
    _db.execute('PRAGMA temp_store=MEMORY');
    _db.execute(
      'CREATE TABLE docs(dir TEXT,name TEXT,body TEXT,search TEXT,pin INTEGER,stamp INTEGER,PRIMARY KEY(dir,name))',
    );
    _db.execute('CREATE INDEX recent ON docs(dir,pin DESC,stamp DESC,name)');
    try {
      _db.execute(
        "CREATE VIRTUAL TABLE words USING fts5(search,tokenize='trigram')",
      );
      _fts = true;
    } on SqliteException {
      // 没有 FTS5 的 SQLite 仍可使用 instr 精确匹配中文。
    }
  }
  bool ready(String dir) => !_closed && _loaded.contains(dir);
  void markReady(String dir) {
    if (!_closed) _loaded.add(dir);
  }

  void close() {
    if (!_closed) {
      _closed = true;
      _db.close();
    }
  }

  void clear(String dir) {
    if (_closed) return;
    _loaded.remove(dir);
    if (_fts) {
      _db.execute(
        'DELETE FROM words WHERE rowid IN (SELECT rowid FROM docs WHERE dir=?)',
        [dir],
      );
    }
    _db.execute('DELETE FROM docs WHERE dir=?', [dir]);
  }

  /// 每批共用一次事务，数据库入口中不跨异步等待持有事务。
  void addBatch(String dir, List<String> names, List<Map<String, dynamic>?> rows) {
    if (_closed) return;
    _db.execute('BEGIN');
    try {
      for (var i = 0; i < names.length; i++) {
        final value = rows[i];
        if (value != null) put(dir, names[i], value, inserting: true);
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void put(String dir, String name, Map<String, dynamic>? value, {bool inserting = false}) {
    if (_closed) return;
    if (_fts && !inserting) {
      _db.execute(
        'DELETE FROM words WHERE rowid IN (SELECT rowid FROM docs WHERE dir=? AND name=?)',
        [dir, name],
      );
    }
    if (value == null) {
      _db.execute('DELETE FROM docs WHERE dir=? AND name=?', [dir, name]);
      return;
    }
    final search = [
      value['title'],
      value['plainText'],
      if (value['tags'] is List) ...value['tags'] as List,
    ].whereType<String>().join('\n').toLowerCase();
    _db.execute('INSERT OR REPLACE INTO docs VALUES (?,?,?,?,?,?)', [
      dir,
      name,
      jsonEncode(value),
      search,
      value['pinned'] == true ? 1 : 0,
      DateTime.tryParse(value['createdAt']?.toString() ?? '')
              ?.microsecondsSinceEpoch ??
          0,
    ]);
    if (_fts && search.isNotEmpty) {
      _db.execute('INSERT INTO words(rowid,search) VALUES (?,?)', [
        _db.lastInsertRowId,
        search,
      ]);
    }
  }

  Map<String, Map<String, int>> dates(String dir, String from, String through) {
    final result = <String, Map<String, int>>{};
    final rows = _db.select(
      "SELECT docs.name AS file,j.key AS day,j.value AS n FROM docs,json_each(docs.body) j WHERE dir=? AND j.key BETWEEN ? AND ? AND j.type IN ('integer','real')",
      [dir, from, through],
    );
    for (final row in rows) {
      (result[row['file'] as String] ??= {})[row['day'] as String] =
          (row['n'] as num).toInt();
    }
    return result;
  }

  List<Map<String, dynamic>> query(
    String dir, {
    String query = '',
    int limit = -1,
    int offset = 0,
  }) {
    final q = query.trim().toLowerCase();
    final args = <Object?>[dir];
    var where = 'dir=?';
    if (q.isNotEmpty) {
      if (_fts && q.runes.length >= 3 && !q.contains('\x00')) {
        where += ' AND rowid IN (SELECT rowid FROM words WHERE words MATCH ?)';
        args.add('"${q.replaceAll('"', '""')}"');
      }
      where += ' AND instr(search,?)>0';
      args.add(q);
    }
    return _db
        .select(
          'SELECT body FROM docs WHERE $where ORDER BY pin DESC,stamp DESC,name LIMIT ? OFFSET ?',
          [...args, limit, offset],
        )
        .map((row) => jsonDecode(row['body'] as String) as Map<String, dynamic>)
        .toList();
  }
}
