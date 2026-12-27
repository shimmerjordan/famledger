import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/ledger_gate.dart';
import '../../app/providers.dart';
import '../../app/shell.dart';
import '../../app/theme.dart';
import '../../app/theme_mode.dart';
import '../../core/colors.dart';
import '../../data/update/app_update.dart';
import '../../platform/capture_channel.dart';
import '../../platform/capture_providers.dart';
import '../assets/asset_widgets.dart' show DetailPane;
import '../recurring/recurring_page.dart';
import '../widgets/widgets.dart';
import 'about_page.dart';
import 'accounts_page.dart';
import 'ai_providers_page.dart';
import 'backup_page.dart';
import 'budgets_page.dart';
import 'capture_page.dart';
import 'categories_page.dart';
import 'currency_page.dart';
import 'members_page.dart';
import '../funds/funds_page.dart';
import 'server_page.dart';

/// 「我的」：三组入口——家里的人和钱怎么分、哪些事自己跑、数据和设备。
///
/// 手机上点进子页；≥ 840 宽时左边是入口列表、右边直接嵌着选中的子页
/// （[selectedSettingsProvider]），右半屏不再空着。
class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final me = ref.watch(sessionProvider)?.me;
    final household = ref.watch(settingsProvider).valueOrNull?.name;
    final wide = widthClassOf(context) == WidthClass.expanded;
    final selected = wide ? ref.watch(selectedSettingsProvider) : null;
    // 查不到就当不知道，不说。
    final capture = ref.watch(captureStateProvider).valueOrNull;
    // 服务端有新版（只管理员关心：升级是 NAS 上的事）。老服务端没这个接口 → null。
    final serverUpdate = (me?.isAdmin ?? false) ? ref.watch(serverUpdateProvider).valueOrNull : null;

    final children = <Widget>[
        _Profile(
          name: me?.label ?? '未登录',
          subtitle: [
            if (household != null && household.isNotEmpty) household,
            if (me != null) '@${me.username}',
            if (me?.isAdmin ?? false) '管理员',
          ].join(' · '),
          emoji: me?.avatarEmoji,
          color: hexColor(me?.color) ?? theme.colorScheme.primary,
        ),
        // 别处有正经入口的不在这儿再摆一份：导入账单在账单页右上角，识别规则在自动记账里，
        // 会员提醒在会员权益的「更多」菜单里。
        _Group('家庭', [
          _Entry(Icons.people_outline, '成员', '/settings/members', selected: selected),
          _Entry(Icons.account_balance_wallet_outlined, '账户', '/settings/accounts', selected: selected),
          _Entry(Icons.savings_outlined, '财富', '/funds', selected: selected),
          _Entry(Icons.local_offer_outlined, '类别', '/settings/categories', selected: selected),
          _Entry(Icons.pie_chart_outline, '预算', '/settings/budgets', selected: selected),
          _Entry(Icons.currency_exchange, '币种与汇率', '/settings/currency', selected: selected),
        ]),
        _Group('自动化', [
          _Entry(
            Icons.auto_awesome_outlined,
            '自动记账',
            '/settings/capture',
            note: switch (capture) {
              ListenerState.off => '没开',
              ListenerState.fragile => '自启动没开',
              ListenerState.stopped || ListenerState.disconnected => '停了',
              ListenerState.on || null => null,
            },
            selected: selected,
          ),
          _Entry(Icons.event_repeat, '周期账单', '/settings/recurring', selected: selected),
          _Entry(Icons.smart_toy_outlined, 'AI 渠道', '/settings/ai', selected: selected),
        ]),
        _Group('数据与设备', [
          // 备份只有管理员动得了，成员点进去什么都做不了，就不摆出来。
          if (me?.isAdmin ?? false)
            _Entry(Icons.backup_outlined, '备份与恢复', '/settings/backup', selected: selected),
          _Entry(
            Icons.dns_outlined,
            '服务器与账号',
            '/settings/server',
            note: (serverUpdate?.hasUpdate ?? false) ? '服务端有新版' : null,
            selected: selected,
          ),
          const _ThemeRow(),
          _Entry(Icons.info_outline, '关于', '/settings/about', selected: selected),
        ]),
    ];

    return Scaffold(
      appBar: AppBar(title: const Text('我的'), actions: const [ThemeModeButton()]),
      body: wide
          ? Row(
              children: [
                SizedBox(
                  width: 320,
                  child: ListView(padding: const EdgeInsets.only(bottom: 32, left: 8), children: children),
                ),
                VerticalDivider(width: 1, color: theme.colorScheme.outlineVariant),
                Expanded(
                  key: const ValueKey('settings-pane'),
                  child: DetailPane(
                    child: LedgerGate(enabled: LedgerGate.needs(selected!), child: settingsPageFor(selected)),
                  ),
                ),
              ],
            )
          : ReadableListView(padding: const EdgeInsets.only(bottom: 32), children: children),
    );
  }
}

/// 宽屏右栏正在看的子页（路由路径）。默认「成员」。
final selectedSettingsProvider = StateProvider<String>((ref) => '/settings/members');

/// 路由路径 → 子页（和 app/router.dart 里的一一对应，这里只是不经路由直接嵌进右栏）。
Widget settingsPageFor(String path) => switch (path) {
  '/funds' => const FundsPage(),
  '/settings/accounts' => const AccountsPage(),
  '/settings/currency' => const CurrencyPage(),
  '/settings/categories' => const CategoriesPage(),
  '/settings/budgets' => const BudgetsPage(),
  '/settings/capture' => const CapturePage(),
  '/settings/recurring' => const RecurringPage(),
  '/settings/ai' => const AiProvidersPage(),
  '/settings/backup' => const BackupPage(),
  '/settings/server' => const ServerPage(),
  '/settings/about' => const AboutPage(),
  _ => const MembersPage(),
};

/// 外观：跟随系统 / 浅色 / 深色，右边写着现在是哪个。
class _ThemeRow extends ConsumerStatefulWidget {
  const _ThemeRow();

  @override
  ConsumerState<_ThemeRow> createState() => _ThemeRowState();
}

class _ThemeRowState extends ConsumerState<_ThemeRow> {
  final _menu = GlobalKey<PopupMenuButtonState<ThemeMode>>();

  @override
  Widget build(BuildContext context) {
    final mode = ref.watch(themeModeProvider);
    final theme = Theme.of(context);
    return ListTile(
      key: const ValueKey('theme-mode-row'),
      leading: const Icon(Icons.contrast_outlined),
      title: const Text('外观'),
      // 菜单贴着右边的值弹出来，整行都点得开。
      trailing: PopupMenuButton<ThemeMode>(
        key: _menu,
        tooltip: '',
        initialValue: mode,
        position: PopupMenuPosition.under,
        onSelected: ref.read(themeModeProvider.notifier).set,
        itemBuilder: (context) => [
          for (final m in ThemeMode.values) PopupMenuItem(value: m, child: Text(themeModeLabel(m))),
        ],
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              themeModeLabel(mode),
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const Icon(Icons.arrow_drop_down, size: 20),
          ],
        ),
      ),
      onTap: () => _menu.currentState?.showButtonMenu(),
    );
  }
}

class _Profile extends StatelessWidget {
  const _Profile({
    required this.name,
    required this.subtitle,
    required this.color,
    this.emoji,
  });

  final String name;
  final String subtitle;
  final Color color;
  final String? emoji;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        8,
        LedgerLayout.pagePadding,
        LedgerLayout.groupGap,
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.16),
              shape: BoxShape.circle,
            ),
            child: Text(
              emoji ?? (name.isEmpty ? '?' : name.characters.first),
              style: theme.textTheme.titleMedium,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: theme.textTheme.titleMedium),
                if (subtitle.isNotEmpty)
                  Text(subtitle, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Group extends StatelessWidget {
  const _Group(this.title, this.entries);

  final String title;
  final List<Widget> entries;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, 16, 8),
          child: Text(
            title,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        ...entries,
        const SizedBox(height: LedgerLayout.groupGap),
      ],
    );
  }
}

class _Entry extends ConsumerWidget {
  const _Entry(this.icon, this.label, this.path, {this.note, this.selected});

  final IconData icon;
  final String label;
  final String path;

  /// 写在行尾的一句现状，不点进去也该知道的才写。
  final String? note;

  /// 宽屏：右栏当前嵌着哪个子页（null = 手机，点了整页打开）。
  final String? selected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final wide = selected != null;
    final theme = Theme.of(context);
    final chevron = wide ? null : const Icon(Icons.chevron_right, size: 20);
    return ListTile(
      key: ValueKey('settings-entry-$path'),
      leading: Icon(icon),
      title: Text(label),
      selected: wide && selected == path,
      trailing: note == null
          ? chevron
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  note!,
                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                ?chevron,
              ],
            ),
      onTap: wide
          ? () => ref.read(selectedSettingsProvider.notifier).state = path
          : () => context.push(path),
    );
  }
}
