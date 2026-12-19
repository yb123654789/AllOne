import 'dart:convert';

import 'package:cryptography/cryptography.dart';

List<int> signedBytes(String name, int size, String digest) =>
    utf8.encode('AllOne-v1\n$name\n$size\n$digest\n');

Future<bool> verifyPackage(
  String name,
  int size,
  String digest,
  String signature,
  String publicKey,
) async {
  try {
    final key = SimplePublicKey(
      base64Decode(publicKey),
      type: KeyPairType.ed25519,
    );
    if (key.bytes.length != 32) return false;
    final sig = base64Decode(signature.trim());
    return sig.length == 64 &&
        await Ed25519().verify(
          signedBytes(name, size, digest),
          signature: Signature(sig, publicKey: key),
        );
  } catch (_) {
    return false;
  }
}
