import 'dart:convert';
import 'dart:io';

import 'package:famledger/data/update/app_update.dart';
import 'package:famledger/platform/update_channel.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// GitHub /releases 列表里的一条。
Map<String, dynamic> release({String tag = 'v9.9.9', String body = '这一版的更新说明', bool prerelease = false}) => {
  'tag_name': tag,
  'body': body,
  if (prerelease) 'prerelease': true,
  'assets': [
    {'name': 'update.json', 'size': 10, 'browser_download_url': 'https://github.com/u'},
    {
      'name': 'famledger-${tag.replaceFirst('v', '')}.apk',
      'size': 123,
      'digest': 'sha256:ABC123',
      'browser_download_url': 'https://github.com/apk-$tag',
    },
  ],
};

/// 接口主路的回答（列表）。
String apiBody({String tag = 'v9.9.9'}) => jsonEncode([release(tag: tag)]);

/// 带 charset 的 JSON 应答：http.Response 不带 content-type 时按 Latin-1 编正文，中文会炸。
http.Response jsonResponse(String body, [int status = 200]) =>
    http.Response(body, status, headers: {'content-type': 'application/json; charset=utf-8'});

/// releases.atom 的样子（备路挑 tag 用）。
String atomBody(List<String> tags) => [
  '<?xml version="1.0" encoding="UTF-8"?><feed>',
  for (final t in tags)
    '<entry><link rel="alternate" type="text/html" '
        'href="https://github.com/shimmerjordan/famledger/releases/tag/v$t"/><title>v$t</title></entry>',
  '</feed>',
].join();

String webBody({String ver = '9.9.9', String notes = '备路的说明'}) => jsonEncode({
  'ver': ver,
  'notes': notes,
  'apk': {'name': 'famledger-$ver.apk', 'size': 123, 'sha': 'abc123'},
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('newer', () {
    test('逐段按数字比，位数不齐补 0，相等不算新', () {
      expect(AppUpdateService.newer('1.10.0', '1.9.9'), isTrue);
      expect(AppUpdateService.newer('2.0.0', '10.1.0'), isFalse);
      expect(AppUpdateService.newer('1.4.1', '1.4'), isTrue);
      expect(AppUpdateService.newer('1.4.0', '1.4.0'), isFalse);
    });

    test('rc：正式版比同号 rc 新，rc 之间逐段比', () {
      expect(AppUpdateService.newer('2.1.0', '2.1.0-rc.2'), isTrue);
      expect(AppUpdateService.newer('2.1.0-rc.1', '2.1.0'), isFalse);
      expect(AppUpdateService.newer('2.1.0-rc.2', '2.1.0-rc.1'), isTrue);
      expect(AppUpdateService.newer('2.1.0-rc.10', '2.1.0-rc.9'), isTrue);
      expect(AppUpdateService.newer('2.1.0-rc.1', '2.1.0-rc.1'), isFalse);
      expect(AppUpdateService.newer('2.1.0-rc.1', '2.0.0'), isTrue);
      expect(AppUpdateService.newer('2.0.0', '2.1.0-rc.1'), isFalse);
    });
  });

  group('AppUpdateService.latest', () {
    test('接口主路：列表回答里挑出 tag、附件名、大小、digest', () async {
      final service = AppUpdateService(
        client: MockClient((req) async {
          expect(req.url.host, 'api.github.com');
          expect(req.url.path, '/repos/shimmerjordan/famledger/releases');
          return jsonResponse(apiBody());
        }),
      );
      final info = await service.latest(currentVersion: '2.0.0');
      expect(info, isNotNull);
      expect(info!.version, '9.9.9');
      expect(info.apkName, 'famledger-9.9.9.apk');
      expect(info.size, 123);
      expect(info.sha, 'ABC123');
      expect(info.downloadUrl, 'https://github.com/apk-v9.9.9');
      expect(info.notes, contains('更新说明'));
    });

    test('单条对象的回答也认（旧口径不炸）', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => jsonResponse(jsonEncode(release()))),
      );
      final info = await service.latest(currentVersion: '2.0.0');
      expect(info!.version, '9.9.9');
    });

    test('没有更新的 → null', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => jsonResponse(apiBody())),
      );
      expect(await service.latest(currentVersion: '9.9.9'), isNull);
      expect(await service.latest(currentVersion: '10.0.0'), isNull);
    });

    test('装着 rc 的：pre 号升了（rc.1 → rc.2）也算新版', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => jsonResponse(jsonEncode([
          release(tag: 'v2.1.0-rc.2', prerelease: true),
          release(tag: 'v2.1.0-rc.1', prerelease: true),
          release(tag: 'v2.0.0'),
        ]))),
      );
      final info = await service.latest(currentVersion: '2.1.0-rc.1');
      expect(info!.version, '2.1.0-rc.2');
      expect(info.apkName, 'famledger-2.1.0-rc.2.apk');
    });

    test('装着 rc 的：等到正式版也要通知', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => jsonResponse(jsonEncode([
          release(tag: 'v2.1.0'),
          release(tag: 'v2.1.0-rc.2', prerelease: true),
        ]))),
      );
      expect((await service.latest(currentVersion: '2.1.0-rc.2'))!.version, '2.1.0');
    });

    test('装着正式版的：列表里的 rc 不推', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => jsonResponse(jsonEncode([
          release(tag: 'v2.1.0-rc.1', prerelease: true),
          release(tag: 'v2.0.0'),
        ]))),
      );
      expect(await service.latest(currentVersion: '2.0.0'), isNull);
    });

    test('草稿跳过', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => jsonResponse(jsonEncode([
          {'tag_name': 'v9.9.9', 'draft': true, 'assets': []},
          release(tag: 'v2.0.1'),
        ]))),
      );
      expect((await service.latest(currentVersion: '2.0.0'))!.version, '2.0.1');
    });

    test('接口不通就走 atom 备路，rc 也认', () async {
      final service = AppUpdateService(
        client: MockClient((req) async {
          if (req.url.host == 'api.github.com') return http.Response('rate limited', 403);
          if (req.url.path.endsWith('/releases.atom')) {
            return http.Response(atomBody(['2.1.0-rc.2', '2.0.0']), 200,
                headers: {'content-type': 'application/atom+xml; charset=utf-8'});
          }
          expect(req.url.path, '/shimmerjordan/famledger/releases/download/v2.1.0-rc.2/update.json');
          return jsonResponse(webBody(ver: '2.1.0-rc.2'));
        }),
      );
      final info = await service.latest(currentVersion: '2.1.0-rc.1');
      expect(info!.version, '2.1.0-rc.2');
      expect(info.sha, 'abc123');
      expect(info.downloadUrl,
          'https://github.com/shimmerjordan/famledger/releases/download/v2.1.0-rc.2/famledger-2.1.0-rc.2.apk');
    });

    test('atom 也不通才退回 latest 名下的 update.json（只认正式版）', () async {
      final service = AppUpdateService(
        client: MockClient((req) async {
          if (req.url.host == 'api.github.com') return http.Response('rate limited', 403);
          if (req.url.path.endsWith('/releases.atom')) return http.Response('nope', 500);
          expect(req.url.path, endsWith('/releases/latest/download/update.json'));
          return jsonResponse(webBody());
        }),
      );
      final info = await service.latest(currentVersion: '2.0.0');
      expect(info!.version, '9.9.9');
      // 这条路上冒出来的 rc 不推给正式版用户
      final rcService = AppUpdateService(
        client: MockClient((req) async {
          if (req.url.host == 'api.github.com') return http.Response('rate limited', 403);
          if (req.url.path.endsWith('/releases.atom')) return http.Response('nope', 500);
          return jsonResponse(webBody(ver: '9.9.9-rc.1'));
        }),
      );
      expect(await rcService.latest(currentVersion: '2.0.0'), isNull);
    });

    test('两条路都不通 → UpdateException，话是给人看的', () async {
      final service = AppUpdateService(
        client: MockClient((req) async => http.Response('nope', 500)),
      );
      await expectLater(
        service.latest(currentVersion: '2.0.0'),
        throwsA(isA<UpdateException>()),
      );
    });
  });

  group('AppUpdateService.download', () {
    test('落盘、报进度；下完的大小不对就删掉重来', () async {
      final dir = await Directory.systemTemp.createTemp('update_test');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/famledger-9.9.9.apk';

      var service = AppUpdateService(
        client: MockClient((req) async => http.Response('abc', 200)),
      );
      const info = ReleaseInfo(
        version: '9.9.9',
        notes: '',
        apkName: 'famledger-9.9.9.apk',
        size: 3,
        sha: '',
        downloadUrl: 'https://github.com/apk',
      );
      final seen = <double>[];
      await service.download(info, path, seen.add);
      expect(File(path).readAsStringSync(), 'abc');
      expect(seen.last, 1.0);
      expect(File('$path.part').existsSync(), isFalse);

      // 大小不对：说好的 10 字节只来了 3 字节。
      service = AppUpdateService(client: MockClient((req) async => http.Response('abc', 200)));
      await expectLater(
        service.download(const ReleaseInfo(
          version: '9.9.9', notes: '', apkName: 'a.apk', size: 10, sha: '', downloadUrl: 'https://github.com/apk',
        ), '${dir.path}/bad.apk', (_) {}),
        throwsA(isA<UpdateException>()),
      );
      expect(File('${dir.path}/bad.apk').existsSync(), isFalse);
      expect(File('${dir.path}/bad.apk.part').existsSync(), isFalse);
    });
  });

  group('AppUpdateController', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('update_ctrl');
      PackageInfo.setMockInitialValues(
        appName: '家账',
        packageName: 'com.famledger.app',
        version: '2.0.0',
        buildNumber: '30',
        buildSignature: '',
      );
    });

    tearDown(() => dir.delete(recursive: true));

    ProviderContainer makeContainer(http.Client client, {String? skipVersion}) {
      SharedPreferences.setMockInitialValues({
        if (skipVersion != null) AppUpdateController.skipKey: skipVersion,
      });
      return ProviderContainer(
        overrides: [
          appUpdateServiceProvider.overrideWithValue(AppUpdateService(client: client)),
          apkDirProvider.overrideWith((ref) async => dir.path),
          updateChannelProvider.overrideWithValue(_FakeChannel()),
        ],
      );
    }

    test('silentCheck：有新版就走到 prompt；「忽略此版本」记着的不再弹', () async {
      final client = MockClient((req) async => jsonResponse(apiBody()));
      var container = makeContainer(client);
      addTearDown(container.dispose);
      await container.read(appUpdateProvider.notifier).silentCheck();
      expect(container.read(appUpdateProvider).phase, AppUpdatePhase.prompt);
      expect(container.read(appUpdateProvider).info!.version, '9.9.9');

      container = makeContainer(client, skipVersion: '9.9.9');
      addTearDown(container.dispose);
      await container.read(appUpdateProvider.notifier).silentCheck();
      expect(container.read(appUpdateProvider).phase, AppUpdatePhase.idle);
    });

    test('silentCheck：查不到不出声', () async {
      final container = makeContainer(MockClient((req) async => http.Response('nope', 500)));
      addTearDown(container.dispose);
      await container.read(appUpdateProvider.notifier).silentCheck();
      expect(container.read(appUpdateProvider).phase, AppUpdatePhase.idle);
    });

    test('manualCheck：已是最新版给人一句话；有新版走 prompt', () async {
      var container = makeContainer(MockClient((req) async => jsonResponse(apiBody(tag: 'v2.0.0'))));
      addTearDown(container.dispose);
      expect(await container.read(appUpdateProvider.notifier).manualCheck(), '已经是最新版');

      container = makeContainer(MockClient((req) async => jsonResponse(apiBody())));
      addTearDown(container.dispose);
      expect(await container.read(appUpdateProvider.notifier).manualCheck(), isNull);
      expect(container.read(appUpdateProvider).phase, AppUpdatePhase.prompt);
    });

    test('downloadAndInstall：下完交给原生；原生说没放行就带着话回弹窗', () async {
      final container = makeContainer(MockClient((req) async {
        if (req.url.host == 'api.github.com') return jsonResponse(apiBody());
        return http.Response('x' * 123, 200); // 和附件里写的大小一致
      }));
      addTearDown(container.dispose);
      final controller = container.read(appUpdateProvider.notifier);
      await controller.silentCheck();
      await controller.downloadAndInstall();
      // _FakeChannel 返回「要先放行」：状态回 prompt、话给人看、下好的文件还在（重试不用重下）。
      final state = container.read(appUpdateProvider);
      expect(state.phase, AppUpdatePhase.prompt);
      expect(state.error, contains('允许家账安装应用'));
      expect(File('${dir.path}/famledger-9.9.9.apk').existsSync(), isTrue);
    });

    test('skipVersion 记住这一版；later 不记', () async {
      final client = MockClient((req) async => jsonResponse(apiBody()));
      final container = makeContainer(client);
      addTearDown(container.dispose);
      final controller = container.read(appUpdateProvider.notifier);
      await controller.silentCheck();
      await controller.skipVersion();
      expect(container.read(appUpdateProvider).phase, AppUpdatePhase.idle);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AppUpdateController.skipKey), '9.9.9');
    });
  });

  group('ServerUpdateInfo', () {
    test('fromJson：hasUpdate 与最新版本号', () {
      final info = ServerUpdateInfo.fromJson({
        'version': '2.0.0',
        'latest': {'version': '2.1.0', 'at': 1},
        'hasUpdate': true,
      });
      expect(info.hasUpdate, isTrue);
      expect(info.latestVersion, '2.1.0');
      expect(ServerUpdateInfo.fromJson({'version': null, 'latest': null, 'hasUpdate': false}).hasUpdate, isFalse);
    });
  });
}

/// 原生那头「没放行安装未知应用」的样子：返回一句给人看的话。
class _FakeChannel extends UpdateChannel {
  @override
  Future<String?> install({required String path, required String sha}) async =>
      '先在打开的那一页里允许家账安装应用，回来再点一次「更新」';
}
