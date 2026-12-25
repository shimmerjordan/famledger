import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../ui/add_tx/add_tx_page.dart';
import '../ui/ai/ai_chat_page.dart';
import '../ui/ai/ai_report_page.dart';
import '../ui/analysis/analysis_page.dart';
import '../ui/assets/asset_routes.dart';
import '../ui/auth/connect_page.dart';
import '../ui/auth/login_page.dart';
import '../ui/auth/setup_page.dart';
import '../ui/funds/fund_detail_page.dart';
import '../ui/funds/fund_form_page.dart';
import '../ui/funds/funds_page.dart';
import '../ui/home/home_page.dart';
import '../ui/import/import_page.dart';
import '../ui/import/import_preview_page.dart';
import '../ui/import/paste_import_page.dart';
import '../ui/recurring/recurring_page.dart';
import '../ui/settings/about_page.dart';
import '../ui/settings/accounts_page.dart';
import '../ui/settings/ai_providers_page.dart';
import '../ui/settings/backup_page.dart';
import '../ui/settings/budgets_page.dart';
import '../ui/settings/capture_page.dart';
import '../ui/settings/categories_page.dart';
import '../ui/settings/currency_page.dart';
import '../ui/settings/members_page.dart';
import '../ui/settings/perk_reminder_page.dart';
import '../ui/settings/rules_page.dart';
import '../ui/settings/server_page.dart';
import '../ui/settings/settings_page.dart';
import '../ui/transactions/transactions_page.dart';
import '../data/repos/session_repo.dart';
import '../data/repos/transactions_repo.dart';
import '../ui/transactions/tx_detail_page.dart';
import 'ledger_gate.dart';
import 'page_frame.dart';
import 'providers.dart';
import 'shell.dart';
import 'startup.dart';

/// 没登录时只能待在这三页里。
const Set<String> kAuthRoutes = {'/connect', '/setup', '/login'};

/// 压在外壳上面的整屏页：≥ 600 宽时左边带着同一条导航轨（page_frame.dart），手机上原样整屏。
/// 主数据还没同步下来过的话，先由 [LedgerGate] 挡着说清楚。
Widget _framed(GoRouterState state, Widget page) {
  final location = state.uri.toString();
  return PageFrame(
    key: ValueKey(state.matchedLocation),
    location: location,
    child: LedgerGate(enabled: LedgerGate.needs(location), child: page),
  );
}

/// 地址里的 `?month=YYYY-MM`；没有或写得不对就是 null（页面按当月来）。
String? _monthOf(GoRouterState state) {
  final month = state.uri.queryParameters['month'] ?? '';
  return RegExp(r'^\d{4}-(0[1-9]|1[0-2])$').hasMatch(month) ? month : null;
}

final routerProvider = Provider<GoRouter>((ref) {
  final refresh = _SessionRefresh(ref);
  ref.onDispose(refresh.dispose);

  // 根 navigator：各 tab 的子页挂在这上面，整屏盖住外壳。每个 router 一把，
  // 测试里一个接一个建 router 时不会撞上同一个 GlobalKey。
  final rootKey = GlobalKey<NavigatorState>(debugLabel: 'root');

  // tab 的子页：整屏，压在外壳上面，但挂在自己那个 tab 下面。点通知冷启动、网页刷新直接落在这一页时，
  // 外壳照样垫在底下：有返回键，平台接线（StartupWiring）也活着。资产的子页同样（见 assetsTabRoute）。
  GoRoute page(String path, GoRouterWidgetBuilder builder) => GoRoute(
    path: path,
    parentNavigatorKey: rootKey,
    builder: (context, state) => _framed(state, builder(context, state)),
  );

  return GoRouter(
    navigatorKey: rootKey,
    initialLocation: '/home',
    refreshListenable: refresh,
    redirect: (context, state) {
      final session = ref.read(sessionProvider);
      final location = state.matchedLocation;
      final isAuthRoute = kAuthRoutes.contains(location);

      if (session == null) {
        // 没连过服务器，登录和首启都没处可发，从连接开始（书签直接指着登录页也一样）；连过的直接去登录。
        final server = ref.read(sessionProvider.notifier).storedBaseUrl;
        if (server == null || server.isEmpty) return location == '/connect' ? null : '/connect';
        return isAuthRoute ? null : '/login';
      }
      return isAuthRoute ? '/home' : null;
    },
    routes: [
      GoRoute(path: '/connect', builder: (context, state) => const ConnectPage()),
      GoRoute(path: '/setup', builder: (context, state) => const SetupPage()),
      GoRoute(path: '/login', builder: (context, state) => const LoginPage()),

      // 五个 Tab 各自一条分支，切 Tab 不丢滚动位置。
      // 外壳外面包一层 StartupWiring：登录后的外壳一挂上，平台接线（原生打开
      // 捕获详情、iOS 分享导入）就活了，不必等用户进某个设置页。
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) =>
            StartupWiring(child: AdaptiveShell(navigationShell: navigationShell, location: state.uri)),
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(path: '/home', builder: (context, state) => const HomePage()),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/transactions',
                builder: (context, state) => const TransactionsPage(),
                routes: [
                  // `new` 必须排在 `:id` 前面。带着一笔没传上去的来（服务器页点的）就照原样填好；
                  // 网页刷新后 extra 没了，就是张空表。
                  page('new', (context, state) {
                    final extra = state.extra;
                    return AddTxPage(retry: extra is OutboxFailure ? extra : null);
                  }),
                  page(':id', (context, state) => TxDetailPage(state.pathParameters['id']!)),
                ],
              ),
            ],
          ),
          StatefulShellBranch(routes: [assetsTabRoute(pagesOn: rootKey)]),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/analysis',
                builder: (context, state) => const AnalysisPage(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/settings',
                builder: (context, state) => const SettingsPage(),
                routes: [
                  page('members', (context, state) => const MembersPage()),
                  page('accounts', (context, state) => const AccountsPage()),
                  page('categories', (context, state) => const CategoriesPage()),
                  page('currency', (context, state) => const CurrencyPage()),
                  page('budgets', (context, state) => const BudgetsPage()),
                  page('recurring', (context, state) => const RecurringPage()),
                  page('rules', (context, state) => const RulesPage()),
                  page('capture', (context, state) => const CapturePage()),
                  page('perk-reminders', (context, state) => const PerkReminderPage()),
                  page('ai', (context, state) => const AiProvidersPage()),
                  page('backup', (context, state) => const BackupPage()),
                  page('server', (context, state) => const ServerPage()),
                  page('about', (context, state) => const AboutPage()),
                ],
              ),
            ],
          ),
        ],
      ),

      // 下面这些地址不在哪个 tab 的地址底下，挂在外面：也是整屏，≥ 600 宽时带着同一条导航轨（_framed）。
      // 基金（钱袋子）在「我的」里管；资产页不再有这一段（理财里的基金是公募基金，一个品类）。
      GoRoute(path: '/funds', builder: (context, state) => _framed(state, const FundsPage())),
      GoRoute(
        path: '/funds/new',
        builder: (context, state) => _framed(state, const FundFormPage()),
      ),
      GoRoute(
        path: '/funds/:id',
        builder: (context, state) => _framed(state, FundDetailPage(state.pathParameters['id']!)),
        routes: [
          GoRoute(
            path: 'edit',
            builder: (context, state) =>
                _framed(state, FundFormPage(id: state.pathParameters['id'])),
          ),
        ],
      ),
      GoRoute(
        path: '/import',
        builder: (context, state) => _framed(state, const ImportPage()),
        routes: [
          GoRoute(
            path: 'preview',
            builder: (context, state) => _framed(state, const ImportPreviewRoute()),
          ),
          GoRoute(
            path: 'paste',
            builder: (context, state) => _framed(state, const PasteImportPage()),
          ),
        ],
      ),
      GoRoute(path: '/ai/chat', builder: (context, state) => _framed(state, AiChatPage(month: _monthOf(state)))),
      GoRoute(
        path: '/ai/report',
        builder: (context, state) =>
            _framed(state, AiReportPage(month: _monthOf(state), writeNow: state.extra == AiReportPage.write)),
      ),
    ],
    errorBuilder: (context, state) => _RouteNotFound(location: state.uri.toString()),
  );
});

/// 登录状态一变就让路由重新判一次 redirect。
class _SessionRefresh extends ChangeNotifier {
  _SessionRefresh(Ref ref) {
    ref.listen<Session?>(sessionProvider, (previous, next) {
      if (previous?.token != next?.token) notifyListeners();
    });
  }
}

class _RouteNotFound extends StatelessWidget {
  const _RouteNotFound({required this.location});

  final String location;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('走错地方了')),
    body: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('没有这个页面：$location'),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => context.go('/home'),
            child: const Text('回首页'),
          ),
        ],
      ),
    ),
  );
}
