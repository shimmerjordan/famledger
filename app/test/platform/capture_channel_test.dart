import 'dart:io';

import 'package:famledger/platform/capture_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(kCaptureChannelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  String? listener;

  setUp(() {
    calls.clear();
    listener = 'on';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'listenerState':
          return listener;
        case 'getAllowedPackages':
          return ['com.tencent.mm', 'com.eg.android.AlipayGphone'];
        case 'getInstalledApps':
          return [
            {'package': 'com.tencent.mm', 'label': '微信'},
            {'package': 'com.eg.android.AlipayGphone', 'label': '支付宝'},
          ];
        case 'notificationPermission':
          return 'denied';
        case 'deviceInfo':
          return {
            'manufacturer': 'Xiaomi',
            'brand': 'Redmi',
            'sdkInt': 33,
            'debug': true,
            'autoStart': false,
            'resultsTaken': true,
          };
        case 'postTestNotification':
          return true;
        default:
          return null;
      }
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('Dart → Native：参数与返回值按契约映射', () async {
    final platform = MethodChannelCapturePlatform();
    addTearDown(platform.dispose);

    expect(platform.isSupported, isTrue);
    expect(await platform.listenerState(), ListenerState.on);
    expect(await platform.getAllowedPackages(), ['com.tencent.mm', 'com.eg.android.AlipayGphone']);

    final apps = await platform.getInstalledApps();
    expect(apps.map((a) => a.label), ['微信', '支付宝']);

    expect(await platform.notificationPermission(), NotificationPermission.denied);
    final device = await platform.deviceInfo();
    expect(device.isMiui, isTrue);
    expect(device.sdkInt, 33);
    expect(device.debug, isTrue);
    expect(device.autoStart, isFalse);
    expect(device.resultsTaken, isTrue);
    expect(DeviceInfo.fromMap(const {}).autoStart, isNull, reason: '查不出来不当成没开');

    await platform.setAllowedPackages(['com.unionpay']);
    expect(calls.last.method, 'setAllowedPackages');
    expect(calls.last.arguments, ['com.unionpay']);

    expect(await platform.postTestNotification('支付宝', '你有一笔35.00元的支出'), isTrue);
    expect(calls.last.arguments, {'title': '支付宝', 'text': '你有一笔35.00元的支出'});
    await platform.openAppDetails();
    expect(calls.last.method, 'openAppDetails');
    await platform.sendWaiting();
    expect(calls.last.method, 'sendWaiting');
  });

  test('通道里的每个方法，两头都认得', () {
    Set<String> askedIn(String path) => RegExp(r"invoke(?:Map|List)?Method(?:<[^(]*>)?\(\s*'(\w+)'")
        .allMatches(File(path).readAsStringSync())
        .map((m) => m.group(1)!)
        .toSet();
    final kotlin = File('android/app/src/main/kotlin/com/famledger/app/capture/CapturePlugin.kt').readAsStringSync();
    final asked = askedIn('lib/platform/capture_channel.dart');
    final background = askedIn('lib/capture/headless_main.dart');
    final answered = RegExp(r'^ {16}"(\w+)" ->', multiLine: true).allMatches(kotlin).map((m) => m.group(1)!).toSet();
    expect(asked, isNotEmpty);
    expect(background, {'headlessReady', 'refreshResult'}, reason: '这两个只有后台那个引擎叫');
    expect(answered, asked.union(background));
  });

  test('监听的五种状态和 ListenerLink.kt 里写的一样；没见过的当没开', () async {
    final kotlin = File('android/app/src/main/kotlin/com/famledger/app/capture/ListenerLink.kt').readAsStringSync();
    final names = RegExp(r'^    const val \w+ = "(\w+)"', multiLine: true).allMatches(kotlin).map((m) => m.group(1)).toSet();
    expect(names, {for (final s in ListenerState.values) s.name});

    final platform = MethodChannelCapturePlatform();
    addTearDown(platform.dispose);
    for (final state in ListenerState.values) {
      listener = state.name;
      expect(await platform.listenerState(), state);
    }
    for (final odd in [null, 'whatever']) {
      listener = odd;
      expect(await platform.listenerState(), ListenerState.off);
    }
  });

  test('Native → Dart：onOpenCapture 进流，回调结果原样回给原生', () async {
    final handled = <String>[];
    final platform = MethodChannelCapturePlatform(
      onOpenCapture: (id) async {
        handled.add(id);
        return true;
      },
    );
    addTearDown(platform.dispose);
    final emitted = <String>[];
    platform.openCapture.listen(emitted.add);

    const codec = StandardMethodCodec();
    Object? reply;
    await messenger.handlePlatformMessage(
      kCaptureChannelName,
      codec.encodeMethodCall(const MethodCall('onOpenCapture', 'cap-1')),
      (data) => reply = data == null ? null : codec.decodeEnvelope(data),
    );
    await Future<void>.delayed(Duration.zero);
    expect(emitted, ['cap-1']);
    expect(handled, ['cap-1']);
    expect(reply, isTrue);
  });

  test('没有处理器时 onOpenCapture 回 false，让原生自己推路由', () async {
    final platform = MethodChannelCapturePlatform();
    addTearDown(platform.dispose);
    const codec = StandardMethodCodec();
    Object? reply;
    await messenger.handlePlatformMessage(
      kCaptureChannelName,
      codec.encodeMethodCall(const MethodCall('onOpenCapture', 'cap-2')),
      (data) => reply = data == null ? null : codec.decodeEnvelope(data),
    );
    expect(reply, isFalse);
  });

  test('不支持的平台一律说不', () async {
    const platform = UnsupportedCapturePlatform();
    expect(platform.isSupported, isFalse);
    expect(await platform.listenerState(), ListenerState.off);
    expect(await platform.getAllowedPackages(), isEmpty);
    expect(await platform.notificationPermission(), NotificationPermission.notRequired);
    expect((await platform.deviceInfo()).isMiui, isFalse);
    await platform.sendWaiting();
  });
}
