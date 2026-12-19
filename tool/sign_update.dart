import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;
import 'package:allone/core/updater/update_signature.dart';

Future<void> main(List<String> args) async {
  final env = Platform.environment;
  if (args.length == 2 && args.first == 'generate') {
    final file = File(args.last).absolute;
    if (p.isWithin(Directory.current.absolute.path, file.path)) {
      throw StateError('请在仓库外离线保存私钥');
    }
    await file.create(exclusive: true);
    final pair = await Ed25519().newKeyPair();
    await file.writeAsString(
      base64Encode(await pair.extractPrivateKeyBytes()),
      flush: true,
    );
    stdout.writeln(
      'UPDATE_PUBLIC_KEY=${base64Encode((await pair.extractPublicKey()).bytes)}',
    );
    return;
  }
  final pair = await Ed25519().newKeyPairFromSeed(
    base64Decode(env['UPDATE_PRIVATE_SEED']!),
  );
  if (base64Encode((await pair.extractPublicKey()).bytes) !=
      env['UPDATE_PUBLIC_KEY']) {
    throw StateError('更新签名密钥不匹配');
  }
  for (final path in args) {
    final file = File(path);
    final digest = (await hash.sha256.bind(file.openRead()).first).toString();
    final signature = await Ed25519().sign(
      signedBytes(p.basename(path), await file.length(), digest),
      keyPair: pair,
    );
    await File('$path.sig')
        .writeAsString(base64Encode(signature.bytes), flush: true);
  }
}
