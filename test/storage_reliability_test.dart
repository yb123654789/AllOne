import 'dart:io';
import 'dart:async';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:allone/core/backup/backup_service.dart';
import 'package:allone/core/storage/atomic_file.dart';
import 'package:allone/core/storage/json_store.dart';

import 'support/mem_store.dart';

class _ReadProbe extends MemStore {
  int active = 0;
  int peak = 0;

  @override
  Future<Map<String, dynamic>?> read(String relativePath) async {
    active++;
    peak = max(peak, active);
    try {
      await Future<void>.delayed(Duration.zero);
      return await super.read(relativePath);
    } finally {
      active--;
    }
  }
}

void main() {
  late Directory root;
  late JsonStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('allone_storage_');
    store = JsonStore(root);
  });
  tearDown(() => root.delete(recursive: true));

  group('单文件写入', () {
    test('读取尚未结束时，同路径的删除等待文件关闭', () async {
      await store.write('a.json', {'n': 1});
      final file = File(p.join(root.path, 'a.json'));
      final opened = Completer<void>(), release = Completer<void>();
      final reader = inFileOrder(file, () async {
        final handle = await file.open();
        opened.complete();
        try {
          await release.future;
        } finally {
          await handle.close();
        }
      });
      await opened.future;
      await expectLater(
        switchWhenIdle(root, () async => fail('不应覆盖正在读取的目录')),
        throwsStateError,
      );
      final deletion = store.delete('a.json');
      await store.write('b.json', {'n': 2});
      expect(await file.exists(), isTrue);
      release.complete();
      await Future.wait([reader, deletion]);
      expect(await file.exists(), isFalse);
    });
    test('快速连续覆盖和删除遵守调用顺序', () async {
      await Future.wait([
        for (var n = 0; n < 25; n++) store.write('a.json', {'n': n}),
      ]);
      expect(await store.read('a.json'), {'n': 24});
      await Future.wait([
        store.writeBytes('a.json', [1, 2]),
        store.delete('a.json'),
      ]);
      expect(await root.list().toList(), isEmpty);
    });

    test('临时文件写到一半失败时保留旧版，可继续保存', () async {
      final file = File(p.join(root.path, 'a.txt'));
      await store.writeText('a.txt', '旧版');
      await expectLater(
        writeAtomic(file, (tmp) async {
          expect(BackupService.isBackupTempArtifact(tmp.path), isTrue);
          await tmp.writeAsString('未写完');
          throw StateError('模拟失败');
        }),
        throwsStateError,
      );
      expect(await store.readText('a.txt'), '旧版');
      expect(await root.list().toList(), hasLength(1));
      await store.writeText('a.txt', '新版');
      expect(await store.readText('a.txt'), '新版');
    });

    test('批量读取限制并发、保序、跳过损坏记录', () async {
      final probe = _ReadProbe();
      for (var i = 0; i < 21; i++) {
        await probe.write('dir/$i.json', {'i': i == 4 ? '错误' : i});
      }
      final items = await probe
          .scanObjects('dir', (j) => j['i'] as int)
          .toList();
      expect(items, [
        for (var i = 0; i < 21; i++)
          if (i != 4) i,
      ]);
      expect(probe.peak, inInclusiveRange(2, 8));
    });
  });

  group('备份恢复', () {
    test('分块恢复压缩、未压缩和空文件，兼容中文路径', () async {
      final random = Random(42);
      final data = List.generate(200000, (_) => random.nextInt(256));
      final archive = Archive()
        ..addFile(ArchiveFile('照片/a.jpg', data.length, data))
        ..addFile(ArchiveFile('b.bin', data.length, data)..compress = false)
        ..addFile(ArchiveFile('empty', 0, <int>[])..compress = false);
      final zip = File(p.join(root.path, 'test.zip'));
      await zip.writeAsBytes(ZipEncoder().encode(archive)!);
      await store.writeText('照片/a.jpg', 'old');
      await BackupService.restoreFromZip(zip.path, destination: root);
      for (final name in ['照片/a.jpg', 'b.bin']) {
        expect(await File(p.join(root.path, name)).readAsBytes(), data);
      }
      expect(await store.readText('empty'), '');
      await zip.delete();
    });

    test('文件内容损坏时校验失败，不覆盖原件', () async {
      final archive = Archive()
        ..addFile(ArchiveFile('a.txt', 4, [1, 2, 3, 4])..compress = false);
      final bytes = ZipEncoder().encode(archive)!;
      final offset =
          30 + bytes[26] + 256 * bytes[27] + bytes[28] + 256 * bytes[29];
      bytes[offset] ^= 1;
      final zip = File(p.join(root.path, 'test.zip'));
      await zip.writeAsBytes(bytes);
      await store.writeText('a.txt', '旧文件');
      await expectLater(
        BackupService.restoreFromZip(zip.path, destination: root),
        throwsFormatException,
      );
      expect(await store.readText('a.txt'), '旧文件');
      expect(await root.list().toList(), hasLength(2));
    });
  });
}
