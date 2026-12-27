import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../app/theme.dart';
import '../../data/update/app_update.dart';
import '../widgets/widgets.dart';

/// 「关于」：叫什么、第几版、账本放在哪、用了哪些开源组件；安卓上还能手动查新版
/// （开屏本来就会顺带查一次，见 app/startup.dart 与 data/update）。
class AboutPage extends ConsumerStatefulWidget {
  const AboutPage({super.key});

  @override
  ConsumerState<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends ConsumerState<AboutPage> {
  /// 从包里读到的版本号（打包时按 CHANGELOG 传进去，见 scripts/version.sh）；读不到就不写，不编一个。
  String? _version;

  @override
  void initState() {
    super.initState();
    _readVersion();
  }

  Future<void> _readVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted || info.version.isEmpty) return;
      // 安装包带流水线的编号；网页和本机随手打的都是 1，写出来没有意义。
      final build = info.buildNumber;
      setState(() => _version = build.isEmpty || build == '1' ? info.version : '${info.version}（$build）');
    } catch (_) {
      // 读不到版本不影响这一页的其他内容。
    }
  }

  Future<void> _checkUpdate() async {
    // 有新版时弹窗由外壳（StartupWiring）统一弹；这里只把「没新版 / 没查成」说给人。
    final message = await ref.read(appUpdateProvider.notifier).manualCheck();
    if (message == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final update = ref.watch(appUpdateProvider);
    final canCheck = ref.read(appUpdateProvider.notifier).supported;
    return Scaffold(
      appBar: AppBar(title: const Text('关于')),
      body: ReadableListView(
        maxWidth: 720,
        padding: const EdgeInsets.only(top: 24, bottom: 40),
        children: [
          Center(
            child: Container(
              width: 64,
              height: 64,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary,
                borderRadius: BorderRadius.circular(LedgerShapes.card + 4),
              ),
              child: Text(
                '账',
                textScaler: TextScaler.noScaling,
                style: theme.textTheme.headlineSmall?.copyWith(color: theme.colorScheme.onPrimary),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text('家账', style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
          if (_version != null) ...[
            const SizedBox(height: 4),
            Text('版本 $_version', style: theme.textTheme.bodySmall, textAlign: TextAlign.center),
          ],
          const SizedBox(height: LedgerLayout.groupGap),
          const ListTile(
            leading: Icon(Icons.storage_outlined),
            title: Text('账本在你自己的服务器上'),
            subtitle: Text('除了你自己配的 AI 服务商和备份网盘，不往别处传。'),
          ),
          if (canCheck)
            ListTile(
              leading: const Icon(Icons.system_update_outlined),
              title: const Text('检查更新'),
              subtitle: const Text('开屏也会自动查；有新版会提示下载并安装'),
              trailing: update.phase == AppUpdatePhase.checking
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.chevron_right),
              onTap: update.phase == AppUpdatePhase.checking ? null : _checkUpdate,
            ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: const Text('开源许可'),
            subtitle: const Text('家账用 MIT 许可证，用到的开源组件都列在里面。'),
            trailing: const Icon(Icons.chevron_right),
            // 宽屏时这一页嵌在右栏里：许可页自己就分左右两栏，得占满整屏。
            onTap: () => showLicensePage(
              context: context,
              applicationName: '家账',
              applicationVersion: _version,
              useRootNavigator: true,
            ),
          ),
        ],
      ),
    );
  }
}
