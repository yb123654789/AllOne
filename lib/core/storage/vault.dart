import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'atomic_file.dart';
import 'data_tree.dart';

/// 每个加密目录有单独的盐。路径、块号和结束标志参与认证，防止调换与截断。
class Vault {
  final SecretKey key;
  final List<int> salt;
  Vault(this.key, this.salt);
  static final _aes = AesGcm.with256bits();
  static const _chunk = 1024 * 1024;
  static const marker = '.vault';
  static Vault? current;
  static Directory? home;
  static List<int> random(int n) {
    final rng = Random.secure();
    return List.generate(n, (_) => rng.nextInt(256));
  }

  static Future<Vault> derive(String password, List<int> salt) async {
    if (password.length < 10 || salt.length != 16) {
      throw const FormatException('口令须至少 10 个字符');
    }
    final key = await Isolate.run(() async {
      final kdf = Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: 600000,
        bits: 256,
      );
      final k = await kdf.deriveKeyFromPassword(
        password: password,
        nonce: salt,
      );
      return k.extractBytes();
    });
    return Vault(SecretKey(key), salt);
  }

  Future<void> descriptor(Directory dir) async {
    final check = await _aes.encrypt(utf8.encode('AllOne-v1'), secretKey: key);
    await File(p.join(dir.path, marker)).writeAsString(
      jsonEncode({
        'v': 1,
        'salt': base64Encode(salt),
        'check': base64Encode(check.concatenation()),
      }),
      flush: true,
    );
  }

  static Future<Vault> unlock(Directory dir, String password) async {
    final file = File(p.join(dir.path, marker));
    final meta = jsonDecode(await file.readAsString());
    if (meta['v'] != 1) throw const FormatException('加密格式不支持');
    final v = await derive(password, base64Decode(meta['salt']));
    final check = SecretBox.fromConcatenation(
      base64Decode(meta['check']),
      nonceLength: 12,
      macLength: 16,
    );
    final data = await _aes.decrypt(check, secretKey: v.key);
    if (utf8.decode(data) != 'AllOne-v1') throw const FormatException('口令校验失败');
    return v;
  }

  static String relative(File f, Directory dir) =>
      DataTree.safeName(p.relative(f.path, from: dir.path));
  static bool protected(String rel) =>
      rel != marker && rel != '.schema' && !rel.startsWith('map_tiles/');
  static Vault? forFile(File f) {
    final dir = home;
    return dir != null &&
            p.isWithin(dir.path, f.path) &&
            protected(relative(f, dir))
        ? current
        : null;
  }

  Future<void> seal(Stream<List<int>> data, File output, String name) async {
    final handle = await output.open(mode: FileMode.write);
    final id = random(16);
    var index = 0;
    try {
      await handle.writeFrom(id);
      Future<void> write(List<int> bytes) async {
        final aad = utf8.encode(
          jsonEncode([1, name, base64Encode(id), index++, bytes.isEmpty]),
        );
        final box = await _aes.encrypt(bytes, secretKey: key, aad: aad);
        final len = ByteData(4)..setUint32(0, bytes.length);
        await handle.writeFrom(len.buffer.asUint8List());
        await handle.writeFrom(box.concatenation());
      }

      await for (final part in data) {
        for (var i = 0; i < part.length; i += _chunk) {
          await write(part.sublist(i, min(i + _chunk, part.length)));
        }
      }
      await write(const []);
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  Stream<List<int>> open(File file, String name) async* {
    final input = await file.open();
    try {
      Future<Uint8List> take(int n) async {
        final bytes = await input.read(n);
        if (bytes.length != n) throw const FormatException('加密文件不完整');
        return bytes;
      }

      final id = await take(16);
      var index = 0;
      while (true) {
        final size = ByteData.sublistView(await take(4)).getUint32(0);
        if (size > _chunk) throw const FormatException('加密文件损坏');
        final aad = utf8.encode(
          jsonEncode([1, name, base64Encode(id), index++, size == 0]),
        );
        final box = SecretBox.fromConcatenation(
          await take(size + 28),
          nonceLength: 12,
          macLength: 16,
        );
        final bytes = await _aes.decrypt(box, secretKey: key, aad: aad);
        if (size == 0) {
          if (await input.readByte() != -1) {
            throw const FormatException('加密文件尾异常');
          }
          break;
        }
        yield bytes;
      }
    } finally {
      await input.close();
    }
  }

  static Future<String> readText(File f) => inFileOrder(f, () async {
    final vault = forFile(f);
    if (vault == null) return f.readAsString();
    return vault.open(f, relative(f, home!)).transform(utf8.decoder).join();
  });

  static Future<void> write(File f, List<int> bytes) {
    final vault = forFile(f);
    return writeAtomic(f, (tmp) async {
      if (vault == null) {
        await tmp.writeAsBytes(bytes, flush: true);
      } else {
        await vault.seal(Stream.value(bytes), tmp, relative(f, home!));
      }
    });
  }

  static Future<void> copyMedia(File src, File dest) async {
    final from = forFile(src), to = forFile(dest);
    final data = from == null
        ? src.openRead()
        : from.open(src, relative(src, home!));
    await writeAtomic(dest, (tmp) async {
      if (to == null) {
        await data.pipe(tmp.openWrite());
      } else {
        await to.seal(data, tmp, relative(dest, home!));
      }
    });
    DataTree.revision++;
  }

  static Future<bool> isEncrypted(Directory dir) =>
      File(p.join(dir.path, marker)).exists();

  static Future<File> preview(File f) async {
    final v = forFile(f);
    if (v == null) return f;
    final dir = await (await temp()).createTemp('view-');
    final file = File(p.join(dir.path, 'view${p.extension(f.path)}'));
    await v.open(f, relative(f, home!)).pipe(file.openWrite());
    return file;
  }

  static Future<Directory> temp() async =>
      Directory(p.join((await getTemporaryDirectory()).path, 'AllOne-preview'))
          .create(recursive: true);

  /// 转换时从原目录读取，全部成功后再切换；不在原文件上原地加解密。
  static Future<void> convertTree(Directory dir, Vault? next) async {
    await _convert(dir, current, next);
    home = dir;
    current = next;
  }

  /// 恢复点与主库独立切换。已加密的旧副本继续沿用各自原有的口令。
  static Future<void> protectPoint(Directory dir, Vault target) =>
      _convert(dir, null, target, snapshot: true);

  static Future<void> _convert(
    Directory dir,
    Vault? before,
    Vault? next, {
    bool snapshot = false,
  }) async {
    await DataTree(dir).change((stage) async {
      if (snapshot && (current != next || await isEncrypted(dir))) {
        throw StateError('加密状态已变化，请重新选择恢复点');
      }
      await for (final f in dir.list(recursive: true, followLinks: false)) {
        if (f is Link) throw const FormatException('无法加密链接目录');
        if (f is! File) continue;
        final name = relative(f, dir);
        if (name == marker) continue;
        final out = File(p.join(stage.path, name));
        await out.parent.create(recursive: true);
        if (!protected(name)) {
          await f.copy(out.path);
          continue;
        }
        final plain = before == null ? f.openRead() : before.open(f, name);
        if (next == null) {
          await plain.pipe(out.openWrite());
        } else {
          await next.seal(plain, out, name);
          await next.open(out, name).drain<void>();
        }
      }
      if (next != null) await next.descriptor(stage);
    }, preserve: false);
    if (snapshot && await DataTree(dir).previous.exists()) {
      throw const FormatException('恢复点已转换，旧副本仍被占用。请关闭占用程序并重新打开恢复点列表。');
    }
  }
}
