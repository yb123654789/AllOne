import 'dart:convert';

import 'package:allone/core/updater/update_models.dart';
import 'package:allone/core/updater/update_service.dart';
import 'package:allone/core/updater/update_signature.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('续传只接受正确区间，若服务端忽略请求则从头开始', () {
    expect(UpdateService.responseOffset(200, null, 100, 120), 0);
    expect(
      UpdateService.responseOffset(206, 'bytes 100-119/120', 100, 120),
      100,
    );
    expect(
      () => UpdateService.responseOffset(206, 'bytes 99-119/120', 100, 120),
      throwsFormatException,
    );
  });
  test('阻止跨仓库下载、伪造名称及版本回放', () {
    const name = 'AllOne-v2.0.0.apk';
    const url =
        'https://github.com/yb123654789/AllOne/releases/download/v2.0.0/$name';
    UpdateAsset asset(String n, String u) =>
        UpdateAsset(name: n, url: u, size: 99, digest: 'b' * 64);
    expect(UpdateService.trustedAsset(asset(name, url), '2.0.0'), isTrue);
    expect(
      UpdateService.trustedAsset(asset('../$name', url), '2.0.0'),
      isFalse,
    );
    expect(
      UpdateService.trustedAsset(
        asset(name, url.replaceAll('github.com', 'fake.invalid')),
        '2.0.0',
      ),
      isFalse,
    );
    expect(UpdateService.trustedAsset(asset(name, url), '2.0.1'), isFalse);
  });
  test('签名绑定名称、长度和摘要', () async {
    final pair = await Ed25519().newKeyPair();
    final key = base64Encode((await pair.extractPublicKey()).bytes);
    final sig = base64Encode(
      (await Ed25519().sign(signedBytes('x', 1, 'abc'), keyPair: pair)).bytes,
    );
    expect(await verifyPackage('x', 1, 'abc', sig, key), isTrue);
    expect(await verifyPackage('y', 1, 'abc', sig, key), isFalse);
    expect(await verifyPackage('x', 2, 'abc', sig, key), isFalse);
    expect(await verifyPackage('x', 1, 'abd', sig, key), isFalse);
  });
}
