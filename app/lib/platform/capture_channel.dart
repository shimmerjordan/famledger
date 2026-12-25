import 'dart:async';

import 'package:flutter/services.dart';

/// `com.famledger/capture` —— 与 `android/.../capture/CapturePlugin.kt` 一一对应。
const String kCaptureChannelName = 'com.famledger/capture';

/// Android 13+ 的 POST_NOTIFICATIONS 状态；更早的系统不需要申请。
enum NotificationPermission { granted, denied, notRequired }

/// 监听现在怎么样（`android/.../capture/ListenerLink.kt`）。
enum ListenerState {
  /// 收得到通知。
  on,

  /// 收得到，可小米没给「自启动」：划掉后台、更新、重启手机以后就停，等人再打开家账才接着记。
  fragile,

  /// 没授权，或者人自己关掉了。
  off,

  /// 本来一直在记，授权被系统收走了（换过安装包、升级过系统）。
  stopped,

  /// 授权开着，系统却没把通知交过来，催过一次也没接上。
  disconnected,
}

/// 可启动的应用（设置页「允许的应用」多选用）。
class InstalledApp {
  const InstalledApp({required this.package, required this.label});

  final String package;
  final String label;

  factory InstalledApp.fromMap(Map<dynamic, dynamic> map) => InstalledApp(
    package: '${map['package'] ?? ''}',
    label: '${map['label'] ?? map['package'] ?? ''}',
  );
}

class DeviceInfo {
  const DeviceInfo({
    this.manufacturer = '',
    this.brand = '',
    this.sdkInt = 0,
    this.debug = false,
    this.autoStart,
    this.resultsTaken = false,
  });

  final String manufacturer;
  final String brand;
  final int sdkInt;

  /// 原生是否 debug 构建（决定「发送测试通知」是否真的会发）。
  final bool debug;

  /// 小米的「自启动」开着没有；别的手机、或者查不出来是 null。
  final bool? autoStart;

  /// 家账最近一条通知是被别的应用收走的（短信转发器这类会这么做）。
  final bool resultsTaken;

  factory DeviceInfo.fromMap(Map<dynamic, dynamic> map) => DeviceInfo(
    manufacturer: '${map['manufacturer'] ?? ''}',
    brand: '${map['brand'] ?? ''}',
    sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 0,
    debug: map['debug'] == true,
    autoStart: map['autoStart'] as bool?,
    resultsTaken: map['resultsTaken'] == true,
  );

  /// 小米 / Redmi / POCO：要多开一个「自启动」。
  bool get isMiui {
    final m = manufacturer.toLowerCase();
    final b = brand.toLowerCase();
    return m.contains('xiaomi') || b == 'xiaomi' || b == 'redmi' || b == 'poco';
  }
}

/// 自动记账的原生能力。Android 走 [MethodChannelCapturePlatform]，
/// 其余平台是 [UnsupportedCapturePlatform]；测试里随便换一个假的。
abstract class CapturePlatform {
  /// 这台设备能不能读其他应用的通知（只有 Android 能）。
  bool get isSupported;

  /// 断了的会先试着接回来，有了结果才回，最多等十秒。
  Future<ListenerState> listenerState();
  Future<void> openListenerSettings();

  /// 系统里这个应用的信息页：「允许受限制的设置」、小米的「自启动」都在那儿。
  Future<void> openAppDetails();
  Future<List<String>> getAllowedPackages();
  Future<void> setAllowedPackages(List<String> packages);
  Future<List<InstalledApp>> getInstalledApps();

  /// 仅调试构建有效：从自家渠道发一条假支付通知给监听器。返回是否真的发了。
  Future<bool> postTestNotification(String title, String text);
  Future<NotificationPermission> notificationPermission();
  Future<void> requestNotificationPermission();
  Future<DeviceInfo> deviceInfo();

  /// 让后台把攒着的补传上去（断网时记的，登录过期那阵子记的），传完才回。
  Future<void> sendWaiting();

  /// 用户点了结果通知：原生把 captureId 递过来。
  Stream<String> get openCapture;
}

/// Android 实现。
class MethodChannelCapturePlatform implements CapturePlatform {
  MethodChannelCapturePlatform({
    MethodChannel channel = const MethodChannel(kCaptureChannelName),
    this.onOpenCapture,
  }) : _channel = channel {
    _channel.setMethodCallHandler(_handle);
  }

  final MethodChannel _channel;

  /// 收到 `onOpenCapture` 时的处理（一般是导航）。返回 true 表示 Dart 已处理，
  /// 原生就不再自己推路由。
  final Future<bool> Function(String captureId)? onOpenCapture;

  final StreamController<String> _openCapture = StreamController<String>.broadcast();

  @override
  bool get isSupported => true;

  @override
  Stream<String> get openCapture => _openCapture.stream;

  Future<dynamic> _handle(MethodCall call) async {
    switch (call.method) {
      case 'onOpenCapture':
        final captureId = '${call.arguments ?? ''}';
        if (captureId.isEmpty) return false;
        _openCapture.add(captureId);
        final handler = onOpenCapture;
        if (handler == null) return false;
        return handler(captureId);
      default:
        throw MissingPluginException('${call.method} 不在主引擎契约里');
    }
  }

  void dispose() {
    _channel.setMethodCallHandler(null);
    _openCapture.close();
  }

  @override
  Future<ListenerState> listenerState() async {
    final raw = await _channel.invokeMethod<String>('listenerState');
    return ListenerState.values.asNameMap()[raw] ?? ListenerState.off;
  }

  @override
  Future<void> openListenerSettings() => _channel.invokeMethod<void>('openListenerSettings');

  @override
  Future<void> openAppDetails() => _channel.invokeMethod<void>('openAppDetails');

  @override
  Future<List<String>> getAllowedPackages() async {
    final raw = await _channel.invokeMethod<List<dynamic>>('getAllowedPackages');
    return raw == null ? const <String>[] : raw.map((e) => '$e').toList();
  }

  @override
  Future<void> setAllowedPackages(List<String> packages) =>
      _channel.invokeMethod<void>('setAllowedPackages', packages);

  @override
  Future<List<InstalledApp>> getInstalledApps() async {
    final raw = await _channel.invokeMethod<List<dynamic>>('getInstalledApps');
    return raw == null
        ? const <InstalledApp>[]
        : raw.whereType<Map<dynamic, dynamic>>().map(InstalledApp.fromMap).toList();
  }

  @override
  Future<bool> postTestNotification(String title, String text) async =>
      await _channel.invokeMethod<bool>('postTestNotification', {'title': title, 'text': text}) ?? false;

  @override
  Future<NotificationPermission> notificationPermission() async {
    final raw = await _channel.invokeMethod<String>('notificationPermission');
    return switch (raw) {
      'granted' => NotificationPermission.granted,
      'denied' => NotificationPermission.denied,
      _ => NotificationPermission.notRequired,
    };
  }

  @override
  Future<void> requestNotificationPermission() =>
      _channel.invokeMethod<void>('requestNotificationPermission');

  @override
  Future<DeviceInfo> deviceInfo() async {
    final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('deviceInfo');
    return raw == null ? const DeviceInfo() : DeviceInfo.fromMap(raw);
  }

  @override
  Future<void> sendWaiting() => _channel.invokeMethod<void>('sendWaiting');
}

/// iOS / Web / 桌面：系统不允许读其他应用的通知，全部按「不支持」回答。
class UnsupportedCapturePlatform implements CapturePlatform {
  const UnsupportedCapturePlatform();

  @override
  bool get isSupported => false;

  @override
  Stream<String> get openCapture => const Stream<String>.empty();

  @override
  Future<ListenerState> listenerState() async => ListenerState.off;

  @override
  Future<void> openListenerSettings() async {}

  @override
  Future<void> openAppDetails() async {}

  @override
  Future<List<String>> getAllowedPackages() async => const <String>[];

  @override
  Future<void> setAllowedPackages(List<String> packages) async {}

  @override
  Future<List<InstalledApp>> getInstalledApps() async => const <InstalledApp>[];

  @override
  Future<bool> postTestNotification(String title, String text) async => false;

  @override
  Future<NotificationPermission> notificationPermission() async =>
      NotificationPermission.notRequired;

  @override
  Future<void> requestNotificationPermission() async {}

  @override
  Future<DeviceInfo> deviceInfo() async => const DeviceInfo();

  @override
  Future<void> sendWaiting() async {}
}
