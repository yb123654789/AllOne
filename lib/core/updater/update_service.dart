import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../storage/app_paths.dart';
import 'update_models.dart';
import 'update_signature.dart';
import '../storage/data_tree.dart';

enum CheckStatus { latest, available, unpublished, failed }

typedef UpdateCheck = ({CheckStatus status, UpdateInfo? info});

/// 下载、验签和安装均由本地用户确认。
class UpdateService {
  UpdateService._();

  /// 发布仓库（GitHub Releases）
  static const String repo = 'yb123654789/AllOne';

  static const String _apiLatest =
      'https://api.github.com/repos/$repo/releases/latest';

  /// 首次使用「数据安全安装包」的版本：从此版本起，升级/卸载都不会删数据。
  /// 低于它的旧版本升级时，默认在更新前自动备份数据目录。
  static const String firstSafeInstallerVersion = '1.2.2';

  /// 当前应用版本（来自 pubspec，如 `1.2.2`）
  static Future<String> currentVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return info.version;
    } catch (_) {
      return '';
    }
  }

  /// 当前平台类型
  static UpdateTarget get target {
    if (Platform.isWindows) return UpdateTarget.windows;
    if (Platform.isAndroid) return UpdateTarget.android;
    return UpdateTarget.other;
  }

  /// 解析 Windows「Internet 选项」里的代理字符串（纯函数，便于单测）。
  ///
  /// 注册表里可能是：
  /// - `127.0.0.1:7890`
  /// - `http=127.0.0.1:7890;https=127.0.0.1:7890`
  /// - `http://127.0.0.1:7890`
  /// 统一取成 `host:port`（优先 https）。
  static String parseWindowsProxy(String proxyServer) {
    var v = proxyServer.trim();
    if (v.isEmpty) return '';
    final https = RegExp(r'https=([^;]+)').firstMatch(v)?.group(1);
    final http = RegExp(r'http=([^;]+)').firstMatch(v)?.group(1);
    v = (https ?? http ?? v).trim();
    v = v.replaceFirst(RegExp(r'^https?://'), '');
    return v.split(';').first.trim();
  }

  /// 读取系统代理。
  ///
  /// 为什么要自己读：Dart 的 HttpClient **默认不使用系统代理**，
  /// 而国内直连 GitHub 基本不通（实测 github.com / api.github.com 直接 RST），
  /// 不接上代理的话应用内更新会永远「检查失败」。
  /// 返回 `host:port`；没有代理返回空串。
  static Future<String> detectSystemProxy() async {
    if (Platform.isWindows) {
      try {
        final r = await Process.run('reg', [
          'query',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
        ]);
        final out = r.stdout.toString();
        final enabled = RegExp(r'ProxyEnable\s+REG_DWORD\s+0x1').hasMatch(out);
        final m = RegExp(r'ProxyServer\s+REG_SZ\s+(\S+)').firstMatch(out);
        if (enabled && m != null) return parseWindowsProxy(m.group(1)!);
      } catch (_) {}
      return '';
    }
    final env = Platform.environment;
    return parseWindowsProxy(
      env['HTTPS_PROXY'] ??
          env['https_proxy'] ??
          env['HTTP_PROXY'] ??
          env['http_proxy'] ??
          '',
    );
  }

  /// 把代理设置应用到 HttpClient 上。
  ///
  /// [proxy]：空串 = 自动（读系统代理）；`direct` = 强制直连；其它 = 指定代理。
  static Future<String> _applyProxy(HttpClient http, String? proxy) async {
    if (proxy == 'direct') {
      http.findProxy = (uri) => 'DIRECT';
      return 'DIRECT';
    }
    final p = (proxy == null || proxy.isEmpty)
        ? await detectSystemProxy()
        : parseWindowsProxy(proxy);
    if (p.isEmpty) {
      http.findProxy = (uri) => 'DIRECT';
      return 'DIRECT';
    }
    http.findProxy = (uri) => 'PROXY $p';
    return 'PROXY $p';
  }

  static const preview = bool.fromEnvironment('ALLONE_PREVIEW');
  static const publicKey = String.fromEnvironment('UPDATE_PUBLIC_KEY');
  static Future<UpdateCheck> check({
    String? currentVersionOverride,
    HttpClient? client,
    String? proxy,
  }) async {
    const failed = (status: CheckStatus.failed, info: null);
    const empty = (status: CheckStatus.unpublished, info: null);
    final current = currentVersionOverride ?? await currentVersion();
    if (current.isEmpty) return failed;
    final http = client ?? HttpClient();
    try {
      http.connectionTimeout = const Duration(seconds: 12);
      await _applyProxy(http, proxy);
      final req = await http.getUrl(
        Uri.parse(
          preview
              ? 'https://api.github.com/repos/$repo/releases?per_page=30'
              : _apiLatest,
        ),
      );
      req.headers.set('Accept', 'application/vnd.github+json');
      req.headers.set('User-Agent', 'AllOne-Updater');
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode == 404) return empty;
      if (resp.statusCode != 200) return failed;
      final json = jsonDecode(
        await resp
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 20)),
      );
      final releases = json is List ? json : [json];
      UpdateInfo? best;
      for (final r in releases.whereType<Map<String, dynamic>>()) {
        if (r['draft'] == true || (!preview && r['prerelease'] == true)) {
          continue;
        }
        final info = parseLatestRelease(r);
        if (info == null || !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(info.version)) {
          continue;
        }
        if (best == null || isNewerVersion(info.version, best.version)) {
          best = info;
        }
      }
      if (best == null) return empty;
      if (!isNewerVersion(best.version, current)) {
        return (status: CheckStatus.latest, info: null);
      }
      return (status: CheckStatus.available, info: best);
    } catch (_) {
      return failed;
    } finally {
      if (client == null) http.close(force: true);
    }
  }

  static Future<UpdateInfo?> checkForUpdate({
    String? currentVersionOverride,
    HttpClient? client,
    String? proxy,
  }) async => (await check(
    currentVersionOverride: currentVersionOverride,
    client: client,
    proxy: proxy,
  )).info;

  static bool trustedAsset(UpdateAsset a, String version) =>
      RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version) &&
      (a.name == 'AllOne-v$version.apk' ||
          a.name == 'AllOne_Setup_v$version.exe') &&
      a.url ==
          'https://github.com/$repo/releases/download/v$version/${a.name}' &&
      a.size > 0 &&
      RegExp(r'^[0-9a-f]{64}$').hasMatch(a.digest);

  static int responseOffset(int status, String? range, int offset, int total) {
    if (status == 200) return 0;
    if (status == 206 && range == 'bytes $offset-${total - 1}/$total') {
      return offset;
    }
    throw const FormatException('下载区间异常，请重试');
  }

  /// 下载产物到临时目录，返回本地文件路径。
  ///
  /// [onProgress] 会收到 (已下载字节, 总字节)，总字节未知时为 0。
  static Future<File> download(
    UpdateAsset asset, {
    required String version,
    void Function(int received, int total)? onProgress,
    HttpClient? client,
    String? proxy,
  }) async {
    if (publicKey.isEmpty || !trustedAsset(asset, version)) {
      throw const FormatException('无法验证更新来源，请检查发布渠道');
    }
    final dir = await _downloadDir();
    final file = File(p.join(dir.path, asset.name));
    final part = File('${file.path}.${asset.digest}.part');
    final http = client ?? HttpClient();
    const timeout = Duration(seconds: 40);
    try {
      http.connectionTimeout = const Duration(seconds: 20);
      await _applyProxy(http, proxy);
      final sigReq = await http.getUrl(Uri.parse('${asset.url}.sig'));
      final sigResp = await sigReq.close().timeout(timeout);
      if (sigResp.statusCode != 200 || sigResp.contentLength > 512) {
        throw const FormatException('更新签名缺失');
      }
      final sig = await sigResp.transform(utf8.decoder).join().timeout(timeout);
      if (!await verifyPackage(
        asset.name,
        asset.size,
        asset.digest,
        sig,
        publicKey,
      )) {
        throw const FormatException('更新签名不匹配，已停止安装。请保留原应用');
      }
      var offset = await part.exists() ? await part.length() : 0;
      if (offset > asset.size) {
        await part.delete();
        offset = 0;
      }
      if (offset < asset.size) {
        final req = await http.getUrl(Uri.parse(asset.url));
        req.headers.set('User-Agent', 'AllOne-Updater');
        if (offset > 0) req.headers.set('Range', 'bytes=$offset-');
        final resp = await req.close().timeout(timeout);
        offset = responseOffset(
          resp.statusCode,
          resp.headers.value('content-range'),
          offset,
          asset.size,
        );
        final sink = await part.open(
          mode: offset > 0 ? FileMode.append : FileMode.write,
        );
        try {
          await for (final chunk in resp.timeout(timeout)) {
            offset += chunk.length;
            if (offset > asset.size) throw const FormatException('安装包长度异常');
            await sink.writeFrom(chunk);
            onProgress?.call(offset, asset.size);
          }
        } finally {
          await sink.close();
        }
      }
      if (await part.length() != asset.size) {
        throw const FormatException('下载中断，可重试续传');
      }
      if (await DataTree.hash(part) != asset.digest) {
        await part.delete();
        throw const FormatException('安装包损坏，已拦截，请重新下载');
      }
      return await part.rename(file.path);
    } finally {
      if (client == null) http.close(force: true);
    }
  }

  /// 下载目录：优先应用私有目录（Android 上 FileProvider 可读），
  /// 桌面端用系统临时目录。
  static Future<Directory> _downloadDir() async {
    if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        final dir = Directory(p.join(ext.path, 'update'));
        if (!await dir.exists()) await dir.create(recursive: true);
        return dir;
      }
    }
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'allone_update'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  // —— 安装 ——

  /// Windows：静默运行安装包覆盖升级。
  ///
  /// 参数含义（Inno Setup）：
  /// - `/SILENT` 只显示进度不显示向导；
  /// - `/SUPPRESSMSGBOXES` 抑制弹窗（卸载旧版时的询问取**默认按钮**，
  ///   而我们的安装包默认是「保留数据」）；
  /// - `/NORESTART` 不自动重启电脑；
  /// - `/CLOSEAPPLICATIONS` 关闭占用文件的程序（即本 App）。
  ///
  /// 返回后调用方应尽快退出应用，让安装程序替换文件。
  static Future<void> installWindows(String installerPath) async {
    if (!Platform.isWindows) {
      throw UnsupportedError('仅 Windows 支持静默安装安装包');
    }
    await Process.start(installerPath, [
      '/SILENT',
      '/SUPPRESSMSGBOXES',
      '/NORESTART',
      '/CLOSEAPPLICATIONS',
      '/ALLONELAUNCH=1',
    ], mode: ProcessStartMode.detached);
  }

  /// Windows：用系统程序打开安装包（用户手动点下一步）。
  static Future<void> openInstallerManually(String path) async {
    await Process.start(path, const [], mode: ProcessStartMode.detached);
  }

  /// Android：调起系统安装界面（覆盖安装，保留数据）。
  ///
  /// 需要 `REQUEST_INSTALL_PACKAGES` 权限 —— 调用方应先请求（见 update_ui）。
  /// 注意：覆盖安装要求新旧 APK **签名一致**（见 android/key.properties）。
  /// 返回 null 表示已成功调起安装界面，否则返回错误说明。
  static Future<String?> installAndroid(String apkPath) async {
    if (!Platform.isAndroid) throw UnsupportedError('仅 Android 支持 APK 安装');
    try {
      final result = await OpenFilex.open(apkPath);
      if (result.type == ResultType.done) return null;
      return '无法调起安装界面（${result.type.name}）：${result.message}';
    } catch (e) {
      return '调用安装器失败：$e';
    }
  }

  // —— 数据安全 ——

  static Future<String> backupDataDir() async =>
      (await DataTree(await AppPaths.dataRoot()).checkpointForUpdate()).path;

  /// 是否需要「更新前备份」：从会删数据的旧版本升级时必须
  static bool needsBackupBeforeUpdate(String currentVersion) =>
      compareVersions(currentVersion, firstSafeInstallerVersion) < 0;

  /// 是否运行在支持的平台（Windows / Android）
  static bool get canSelfUpdate =>
      !kIsWeb && (Platform.isWindows || Platform.isAndroid);
}
