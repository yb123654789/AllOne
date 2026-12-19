import 'dart:convert';
import 'dart:io';

import 'package:allone/core/backup/sync_service.dart';
import 'package:allone/core/storage/vault.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('双端独立密钥、重复收包、离线冲突、删除冲突和损坏包', () async {
    final base = await Directory.systemTemp.createTemp();
    addTearDown(() => base.delete(recursive: true));
    Future<SyncService> device(String id) async {
      final dir = await Directory('${base.path}/$id').create();
      await Directory('${dir.path}/diary').create();
      final key = Vault(SecretKey(Vault.random(32)), Vault.random(16));
      await key.descriptor(dir);
      return SyncService(dir, key);
    }

    final a = await device('a'), b = await device('b');
    const path = 'diary/one.json';
    File record(SyncService d) => File('${d.root.path}/$path');
    Future<void> write(SyncService d, int n) =>
        d.vault.seal(Stream.value(utf8.encode('{"n":$n}')), record(d), path);
    Future<String> read(SyncService d) =>
        d.vault.open(record(d), path).transform(utf8.decoder).join();
    Future<bool?> unexpected(String name, bool local, bool other) async =>
        fail('意外冲突');
    const media = 'diary/one/media/image.bin';
    File attachment(SyncService d) => File('${d.root.path}/$media');
    await attachment(a).parent.create(recursive: true);
    await a.vault.seal(Stream.value([1, 2, 3]), attachment(a), media);
    await write(a, 1);
    await a.export();
    await b.merge(a, unexpected);
    await b.merge(a, unexpected);
    expect(await read(b), '{"n":1}');
    await write(a, 2);
    await write(b, 3);
    await a.export();
    await expectLater(
      b.merge(a, (_, _, _) async => null),
      throwsFormatException,
    );
    expect(await read(b), '{"n":3}');
    await b.merge(a, (_, _, _) async => true);
    expect(await read(b), '{"n":2}');
    await b.export();
    await a.merge(b, unexpected);
    await record(a).delete();
    await attachment(a).delete();
    await a.export();
    const withFile = '{"n":4,"media":[{"file":"image.bin"}]}';
    await b.vault.seal(Stream.value(utf8.encode(withFile)), record(b), path);
    await b.merge(a, (_, local, other) async {
      expect(other, isTrue);
      return false;
    });
    await b.export();
    await a.merge(b, unexpected);
    expect(await read(a), withFile);
    expect(await a.vault.open(attachment(a), media).expand((c) => c).toList(), [1, 2, 3]);
    await write(b, 5);
    await expectLater(a.merge(b, unexpected), throwsFormatException);
    expect(await read(a), withFile);
    expect(await a.vault.open(attachment(a), media).expand((c) => c).toList(), [1, 2, 3]);
  });
}
