import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// `com.famledger/update` —— 与 `android/.../update/UpdatePlugin.kt` 一一对应。
/// 下载在 Dart 这边（有进度好画）；核对与安装必须在原生那头做：SHA-256、包名、
/// 签名是不是现在装的同一把密钥，都过了才唤起系统安装器，还要先看「安装未知应用」
/// 放行了没有。没有原生通道的平台（Web、桌面、测试）吞掉 MissingPluginException。
class UpdateChannel {
  static const MethodChannel _channel = MethodChannel('com.famledger/update');

  /// 核对 [path] 的安装包并唤起安装器。返回 null = 安装器已接手；
  /// 不然返回能直接给人看的原因（没放行「安装未知应用」时原生已把那一页打开）。
  Future<String?> install({required String path, required String sha}) async {
    try {
      return await _channel.invokeMethod<String>('install', {'path': path, 'sha': sha});
    } on MissingPluginException {
      return '这个平台装不了安装包';
    } on PlatformException catch (e) {
      return e.message ?? '安装没成，再试一次';
    }
  }
}

final updateChannelProvider = Provider<UpdateChannel>((ref) => UpdateChannel());
