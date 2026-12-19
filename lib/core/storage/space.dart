import 'dart:io';

import 'package:flutter/services.dart';

class Space {
  static const channel = MethodChannel('allone/storage');
  static Future<int> size(Directory dir) async {
    var sum = 0;
    await for (final item in dir.list(recursive: true, followLinks: false)) {
      if (item is File) sum += await item.length();
    }
    return sum;
  }

  static void compare(int available, int requiredBytes) {
    if (available < requiredBytes) {
      throw const FormatException('可用空间不足，请腾出空间后重试。原数据已保留。');
    }
  }

  static Future<void> check(Directory dir, int requiredBytes) async {
    int? available;
    try {
      if (Platform.isAndroid) {
        available = await channel.invokeMethod<int>('space');
      } else if (Platform.isWindows) {
        final result = await Process.run(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'[IO.DriveInfo]::new([IO.Path]::GetPathRoot($env:ALLONE_DIR)).AvailableFreeSpace',
          ],
          environment: {'ALLONE_DIR': dir.absolute.path},
        );
        available = int.tryParse(result.stdout.toString().trim());
      } else {
        final result = await Process.run('df', ['-Pk', dir.absolute.path]);
        final line = result.stdout.toString().trim().split('\n').last;
        available = int.parse(line.split(RegExp(r'\s+'))[3]) * 1024;
      }
    } catch (_) {
      // 部分沙箱或网络盘不提供容量，仍需写完临时副本才能切换。
    }
    if (available != null) compare(available, requiredBytes);
  }
}
