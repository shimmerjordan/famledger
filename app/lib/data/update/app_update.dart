import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/providers.dart';
import '../../platform/update_channel.dart';

/// 开屏查新版：GitHub Releases 是唯一发布处，Release 的 tag 就是版本（口径同
/// scripts/version.sh 与 car-megaphone）。主路走 api.github.com 的 /releases 列表；
/// 有的网络连得通 github.com 却连不通 api.github.com，备路走 releases.atom 选出
/// tag、再拿该 tag 下发布时挂上去的 update.json。
///
/// rc（预发布）也算新版，但只给装着 rc 的人看：正式版用户不打扰，rc 用户能等到
/// 下一个 rc 和正式版。GitHub 的 /releases/latest 不含预发布，所以两头都查列表。
///
/// 只有安卓走这条路：iOS 没有商店分发，网页版跟着镜像走、刷新就是新的。
/// 下载完的安装包在原生那头核对 SHA-256、包名、签名（platform/update_channel.dart
/// ↔ android/.../update/UpdatePlugin.kt），核对不过不交给安装器。
class AppUpdateService {
  AppUpdateService({http.Client? client})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;

  static const String repo = 'shimmerjordan/famledger';
  static const String _apiUrl = 'https://api.github.com/repos/$repo/releases?per_page=15';
  static const String _atomUrl = 'https://github.com/$repo/releases.atom';
  static const String _webUrl = 'https://github.com/$repo/releases/latest/download/update.json';
  static final RegExp _apkName = RegExp(r'^famledger-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)\.apk$');
  static final RegExp _atomTag = RegExp(r'/releases/tag/v([^"<\s]+)');

  final http.Client _client;
  final bool _ownsClient;

  void close() {
    if (_ownsClient) _client.close();
  }

  /// 比 [currentVersion] 新的最新 Release；没有更新的就是 null。查不到抛 [UpdateException]。
  Future<ReleaseInfo?> latest({required String currentVersion}) async {
    try {
      return await _fromApi(currentVersion);
    } catch (e) {
      // 接口那条不通（连不上、限流）换网页那条，和 car-megaphone 一样的走法。
      try {
        return await _fromWeb(currentVersion);
      } catch (_) {
        if (e is UpdateException) throw e;
        throw UpdateException('连不上 GitHub，换个网络再试');
      }
    }
  }

  /// 这一版该不该推给装着 [currentVersion] 的人：rc 只给 rc 用户看。
  static bool _eligible(String version, String currentVersion) =>
      currentVersion.contains('-') || !version.contains('-');

  Future<ReleaseInfo?> _fromApi(String currentVersion) async {
    final res = await _get(Uri.parse(_apiUrl), 'application/vnd.github+json');
    final dynamic decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw UpdateException('GitHub 的回答看不懂，过一会儿再试');
    }
    final releases = decoded is List ? decoded : [decoded];
    if (releases.isEmpty) throw UpdateException('GitHub 上还没有发布过版本');
    ReleaseInfo? best;
    var sawNewer = false;
    for (final r in releases) {
      if (r is! Map<String, dynamic> || r['draft'] == true) continue;
      final version = '${r['tag_name'] ?? ''}'.replaceFirst('v', '');
      if (!_eligible(version, currentVersion) || !newer(version, currentVersion)) continue;
      sawNewer = true;
      if (best != null && !newer(version, best.version)) continue;
      final info = _releaseInfo(r, version);
      if (info != null) best = info;
    }
    if (best == null && sawNewer) throw UpdateException('这一版里没有 APK 附件');
    return best;
  }

  /// 从一条 Release 里挑出 APK 附件；tag 不像版本号、或没有 APK 附件都是 null。
  ReleaseInfo? _releaseInfo(Map<String, dynamic> j, String version) {
    if (!_apkName.hasMatch('famledger-$version.apk')) return null;
    for (final asset in (j['assets'] as List<dynamic>? ?? const [])) {
      if (asset is! Map<String, dynamic>) continue;
      final name = '${asset['name'] ?? ''}';
      if (!_apkName.hasMatch(name)) continue;
      final digest = '${asset['digest'] ?? ''}';
      return ReleaseInfo(
        version: version,
        notes: '${j['body'] ?? ''}'.trim(),
        apkName: name,
        size: (asset['size'] as num?)?.toInt() ?? 0,
        sha: digest.startsWith('sha256:') ? digest.substring(7) : '',
        downloadUrl: '${asset['browser_download_url'] ?? ''}',
      );
    }
    return null;
  }

  Future<ReleaseInfo?> _fromWeb(String currentVersion) async {
    try {
      // atom 列着最近一批 Release 的 tag（预发布也在里面），选出该推的那个，
      // 再拿它名下的 update.json（发布时和 APK 一起挂上去的）。
      final res = await _get(Uri.parse(_atomUrl), 'application/atom+xml');
      final tag = _pickAtomTag(res.body, currentVersion);
      if (tag == null) return null;
      final info = await _fromWebJson('https://github.com/$repo/releases/download/v$tag/update.json');
      return newer(info.version, currentVersion) ? info : null;
    } catch (_) {
      // atom 也不通：退回 latest 名下的 update.json（这条路只认正式版）。
      final info = await _fromWebJson(_webUrl);
      return newer(info.version, currentVersion) && _eligible(info.version, currentVersion) ? info : null;
    }
  }

  String? _pickAtomTag(String body, String currentVersion) {
    String? best;
    for (final m in _atomTag.allMatches(body)) {
      final v = m.group(1)!;
      if (!_eligible(v, currentVersion) || !newer(v, currentVersion)) continue;
      if (best == null || newer(v, best)) best = v;
    }
    return best;
  }

  Future<ReleaseInfo> _fromWebJson(String url) async {
    final res = await _get(Uri.parse(url), 'application/json');
    final Map<String, dynamic> j;
    final Map<String, dynamic> apk;
    try {
      j = jsonDecode(res.body) as Map<String, dynamic>;
      apk = j['apk'] as Map<String, dynamic>;
    } catch (_) {
      throw UpdateException('GitHub 的回答看不懂，过一会儿再试');
    }
    final version = '${j['ver'] ?? ''}';
    final name = '${apk['name'] ?? ''}';
    if (!_apkName.hasMatch(name)) throw UpdateException('update.json 里没有 APK');
    return ReleaseInfo(
      version: version,
      notes: '${j['notes'] ?? ''}'.trim(),
      apkName: name,
      size: (apk['size'] as num?)?.toInt() ?? 0,
      sha: '${apk['sha'] ?? ''}',
      downloadUrl: 'https://github.com/$repo/releases/download/v$version/$name',
    );
  }

  Future<http.Response> _get(Uri url, String accept) async {
    final http.Response res;
    try {
      res = await _client
          .get(url, headers: {'accept': accept, 'user-agent': 'FamLedger'})
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw UpdateException('连不上 GitHub，换个网络再试');
    } catch (_) {
      throw UpdateException('连不上 GitHub，换个网络再试');
    }
    if (res.statusCode == 404) throw UpdateException('GitHub 上还没有发布过版本');
    if (res.statusCode == 403 || res.statusCode == 429) {
      throw UpdateException('GitHub 嫌这个网络查得太勤，过一小时再试');
    }
    if (res.statusCode != 200) throw UpdateException('GitHub 出错了（${res.statusCode}），过一会儿再试');
    return res;
  }

  /// 下载 APK 到 [destPath]（先写 `.part` 再改名）。断过就重下这一份；已下完整的直接用。
  Future<void> download(ReleaseInfo info, String destPath, void Function(double progress) onProgress) async {
    final dest = File(destPath);
    if (info.size > 0 && dest.existsSync() && dest.lengthSync() == info.size) {
      onProgress(1);
      return;
    }
    final part = File('$destPath.part');
    part.parent.createSync(recursive: true);
    final request = http.Request('GET', Uri.parse(info.downloadUrl));
    request.headers['user-agent'] = 'FamLedger';
    final http.StreamedResponse res;
    try {
      res = await _client.send(request);
    } catch (_) {
      throw UpdateException('连不上 GitHub，换个网络再试');
    }
    if (res.statusCode != 200) {
      throw UpdateException('下载没成（HTTP ${res.statusCode}），再试一次');
    }
    final total = res.contentLength ?? info.size;
    var done = 0;
    final sink = part.openWrite(mode: FileMode.write);
    try {
      await for (final chunk in res.stream) {
        sink.add(chunk);
        done += chunk.length;
        if (total > 0) onProgress((done / total).clamp(0.0, 1.0));
      }
      await sink.flush();
    } catch (_) {
      await sink.close();
      throw UpdateException('下载断了，再试一次');
    }
    await sink.close();
    if (info.size > 0 && done != info.size) {
      part.deleteSync();
      throw UpdateException('下载下来的大小不对，再下一次');
    }
    if (dest.existsSync()) dest.deleteSync();
    part.renameSync(destPath);
    onProgress(1);
  }

  /// a 比 b 新。数字段一段一段比，1.10.0 比 1.9.9 新；版本号相同时正式版比 rc 新
  /// （2.1.0 > 2.1.0-rc.2），rc 之间再逐段比（rc.2 > rc.1，纯数字段比带字母的老，
  /// 同 semver 规矩）。口径同服务端 modules/system.js。
  static bool newer(String a, String b) {
    final sa = _splitPre(a);
    final sb = _splitPre(b);
    final x = sa.$1.split('.');
    final y = sb.$1.split('.');
    for (var i = 0; i < (x.length > y.length ? x.length : y.length); i++) {
      final m = _part(i < x.length ? x[i] : '');
      final n = _part(i < y.length ? y[i] : '');
      if (m != n) return m > n;
    }
    final pa = sa.$2;
    final pb = sb.$2;
    if (pa.isEmpty && pb.isEmpty) return false;
    if (pa.isEmpty) return true;
    if (pb.isEmpty) return false;
    final x2 = pa.split('.');
    final y2 = pb.split('.');
    for (var i = 0; i < (x2.length > y2.length ? x2.length : y2.length); i++) {
      if (i >= x2.length) return false; // 段少的老：rc.1 < rc.1.1
      if (i >= y2.length) return true;
      final m = int.tryParse(x2[i]);
      final n = int.tryParse(y2[i]);
      if (m != null && n != null) {
        if (m != n) return m > n;
        continue;
      }
      if (m != null) return false; // 纯数字段比带字母的老（semver 规矩）
      if (n != null) return true;
      final c = x2[i].compareTo(y2[i]);
      if (c != 0) return c > 0;
    }
    return false;
  }

  /// `2.1.0-rc.1` → (`2.1.0`, `rc.1`)。
  static (String, String) _splitPre(String v) {
    final i = v.indexOf('-');
    return i < 0 ? (v, '') : (v.substring(0, i), v.substring(i + 1));
  }

  static int _part(String s) {
    final digits = s.replaceFirst(RegExp(r'\D.*$'), '');
    return int.tryParse(digits) ?? 0;
  }
}

/// 能直接给人看的失败原因。
class UpdateException implements Exception {
  UpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// GitHub 上最新一版的信息。
class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.notes,
    required this.apkName,
    required this.size,
    required this.sha,
    required this.downloadUrl,
  });

  final String version;
  final String notes;
  final String apkName;
  final int size;

  /// SHA-256（十六进制小写）；拿不到就是空串，原生那头会跳过这道核对（包名和签名照核）。
  final String sha;
  final String downloadUrl;
}

// ---------------------------------------------------------------- Riverpod

final appUpdateServiceProvider = Provider<AppUpdateService>((ref) {
  final service = AppUpdateService();
  ref.onDispose(service.close);
  return service;
});

enum AppUpdatePhase { idle, checking, prompt, downloading, installing }

class AppUpdateState {
  const AppUpdateState({
    this.phase = AppUpdatePhase.idle,
    this.info,
    this.progress = 0,
    this.error,
  });

  final AppUpdatePhase phase;
  final ReleaseInfo? info;
  final double progress;

  /// 弹窗里给人看的一句失败原因；null = 没话说。
  final String? error;

  AppUpdateState copyWith({
    AppUpdatePhase? phase,
    ReleaseInfo? info,
    double? progress,
    String? error,
    bool clearError = false,
  }) => AppUpdateState(
    phase: phase ?? this.phase,
    info: info ?? this.info,
    progress: progress ?? this.progress,
    error: clearError ? null : (error ?? this.error),
  );
}

/// 更新弹窗的状态机。开屏 [silentCheck]（不提示失败），「关于」页 [manualCheck]（把结果说给人）。
class AppUpdateController extends Notifier<AppUpdateState> {
  /// 「忽略此版本」记在哪（shared_preferences）。
  static const String skipKey = 'appUpdate.skipVersion';

  /// 这次进程里问过了没有：开屏问一次就够，别每次回到前台都弹。
  bool _askedThisRun = false;

  @override
  AppUpdateState build() => const AppUpdateState();

  bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<String> _currentVersion() async {
    final info = await PackageInfo.fromPlatform();
    return info.version;
  }

  /// 开屏顺带查一次：没成不出声，有新版且没被忽略过才弹。
  Future<void> silentCheck() async {
    if (!supported || _askedThisRun || state.phase != AppUpdatePhase.idle) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final info = await ref.read(appUpdateServiceProvider).latest(currentVersion: await _currentVersion());
      if (info == null || prefs.getString(skipKey) == info.version) return;
      _askedThisRun = true;
      state = AppUpdateState(phase: AppUpdatePhase.prompt, info: info);
    } catch (_) {
      // 顺带查的：连不上就算了。
    }
  }

  /// 手动「检查更新」。返回 null = 有新版、弹窗已就位；不然返回要给人看的一句话。
  Future<String?> manualCheck() async {
    if (!supported) return '这个平台不用装包：网页跟着服务器走，刷新就是新的';
    state = const AppUpdateState(phase: AppUpdatePhase.checking);
    try {
      final info = await ref.read(appUpdateServiceProvider).latest(currentVersion: await _currentVersion());
      if (info == null) {
        state = const AppUpdateState();
        return '已经是最新版';
      }
      _askedThisRun = true;
      state = AppUpdateState(phase: AppUpdatePhase.prompt, info: info);
      return null;
    } on UpdateException catch (e) {
      state = const AppUpdateState();
      return e.message;
    } catch (_) {
      state = const AppUpdateState();
      return '连不上 GitHub，换个网络再试';
    }
  }

  /// 「更新」：下载（有进度）→ 交给原生核对并唤起安装器。失败回到弹窗，能重试。
  Future<void> downloadAndInstall() async {
    final info = state.info;
    if (info == null) return;
    if (state.phase == AppUpdatePhase.downloading || state.phase == AppUpdatePhase.installing) return;
    state = AppUpdateState(phase: AppUpdatePhase.downloading, info: info);
    try {
      final base = await ref.read(apkDirProvider.future);
      final path = '$base/${info.apkName}';
      await ref.read(appUpdateServiceProvider).download(
        info,
        path,
        (p) => state = state.copyWith(progress: p),
      );
      state = AppUpdateState(phase: AppUpdatePhase.installing, info: info, progress: 1);
      final problem = await ref.read(updateChannelProvider).install(path: path, sha: info.sha);
      if (problem != null) {
        state = AppUpdateState(phase: AppUpdatePhase.prompt, info: info, progress: 1, error: problem);
      } else {
        // 安装器已经接手；装完 App 会被系统重启，这边收摊就行。
        state = const AppUpdateState();
      }
    } on UpdateException catch (e) {
      state = AppUpdateState(phase: AppUpdatePhase.prompt, info: info, error: e.message);
    } catch (_) {
      state = AppUpdateState(phase: AppUpdatePhase.prompt, info: info, error: '没下下来，再试一次');
    }
  }

  /// 「稍后」：这次不更，下次打开再问。
  void later() {
    state = const AppUpdateState();
  }

  /// 「忽略此版本」：这一版不再弹；「关于」页里还是能手动更。
  Future<void> skipVersion() async {
    final version = state.info?.version;
    if (version != null) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(skipKey, version);
    }
    state = const AppUpdateState();
  }
}

final appUpdateProvider = NotifierProvider<AppUpdateController, AppUpdateState>(
  AppUpdateController.new,
);

/// 下好的 APK 放哪。用文件目录（不是缓存）：下载动辄几十 MB，系统的缓存清理
/// 不该把它删在半路；FileProvider 的 `updates` 路径对着这里（res/xml/update_paths.xml）。
final apkDirProvider = FutureProvider<String>((ref) async {
  final docs = await getApplicationDocumentsDirectory();
  final dir = Directory('${docs.path}/updates');
  await dir.create(recursive: true);
  return dir.path;
});

// ---------------------------------------------------------------- 服务端更新提示

/// 服务端报告的版本状况（GET /system/update）。老服务端没有这个接口 → null，不提。
class ServerUpdateInfo {
  const ServerUpdateInfo({this.version, this.latestVersion, this.hasUpdate = false});

  factory ServerUpdateInfo.fromJson(Map<String, dynamic> json) {
    final latest = json['latest'];
    return ServerUpdateInfo(
      version: json['version'] as String?,
      latestVersion: latest is Map<String, dynamic> ? latest['version'] as String? : null,
      hasUpdate: json['hasUpdate'] == true,
    );
  }

  /// 服务端自己那一版；不知道就是 null。
  final String? version;
  final String? latestVersion;
  final bool hasUpdate;
}

/// 只有登录了才问；问不到（断网、老服务端、限流）就当没话说——它只是提示，不拦任何功能。
final serverUpdateProvider = FutureProvider<ServerUpdateInfo?>((ref) async {
  if (ref.watch(sessionProvider) == null) return null;
  try {
    return ServerUpdateInfo.fromJson(await ref.watch(apiProvider).get('/system/update'));
  } catch (_) {
    return null;
  }
});
