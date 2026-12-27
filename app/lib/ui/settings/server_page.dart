import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../capture/merchant_memory.dart' show shopLabel;
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/api/api_client.dart';
import '../../data/repos/transactions_repo.dart';
import '../../data/update/app_update.dart';
import '../transactions/tx_actions.dart';
import '../transactions/tx_providers.dart';
import '../widgets/widgets.dart';
import 'manage_widgets.dart';

/// 服务器与账号：地址、当前成员、改密码、切服务器、退出登录。
///
/// 断网时记的账平时自己会补传，这里不占地方；只有还没传上去、或者服务器没收下的，才排在最上面。
class ServerPage extends ConsumerStatefulWidget {
  const ServerPage({super.key});

  @override
  ConsumerState<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends ConsumerState<ServerPage> {
  int _pending = 0;
  bool _busy = false;

  /// 点过「立即上传」还是没传上去。
  bool _stillPending = false;
  List<OutboxFailure> _failed = const [];

  /// 读本地队列 / 清被拒记录出了错：一句说明 + 对应的重试动作，行内显示
  /// （initState 里没法弹 SnackBar，而且这种错要一直看得见，直到重试成功）。
  ({String message, Future<void> Function() retry})? _problem;

  @override
  void initState() {
    super.initState();
    _loadPending();
  }

  Future<void> _loadPending() async {
    final repo = ref.read(transactionsRepoProvider);
    try {
      final count = await repo.pendingCount();
      final failed = await repo.loadFailed();
      if (!mounted) return;
      setState(() {
        _pending = count;
        _failed = failed;
        _stillPending = _stillPending && count > 0;
        _problem = null;
      });
    } catch (e) {
      // 本地存储读不出来：不能装作「都同步完了」，也不能让整页崩掉。
      if (!mounted) return;
      setState(
        () => _problem = (message: describeError(e), retry: _loadPending),
      );
    }
  }

  Future<void> _askClearFailed() async {
    if (await _confirm('清除这 ${_failed.length} 笔？', '它们没记进账本，清掉就找不回来了。', action: '清除')) {
      await _clearFailed();
    }
  }

  Future<void> _clearFailed() async {
    try {
      await ref.read(transactionsRepoProvider).clearFailed();
      if (!mounted) return;
      ref.invalidate(failedUploadsProvider);
      setState(() {
        _failed = const [];
        _problem = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _problem = (message: describeError(e), retry: _clearFailed),
      );
    }
  }

  /// 传完了那一行自己就没了；还剩着就在那一行里说。
  Future<void> _flush() async {
    setState(() => _busy = true);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await ref.read(transactionsRepoProvider).flushOutbox();
      refreshTxViews(container);
      _stillPending = true;
      await _loadPending();
    } catch (e) {
      if (mounted) setState(() => _problem = (message: describeError(e), retry: _flush));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 带着原来的内容去记一笔；记好了回来，这一条就不在了。
  Future<void> _redo(OutboxFailure failure) async {
    await context.push('/transactions/new', extra: failure);
    if (mounted) await _loadPending();
  }

  Future<void> _changePassword() async {
    final messenger = ScaffoldMessenger.of(context);
    final changed = await showManageSheet<bool>(context, (_) => const _ChangePasswordSheet());
    if (changed == true) messenger.showSnackBar(const SnackBar(content: Text('密码已更新，别的设备要重新登录')));
  }

  Future<void> _logout({required String goTo}) async {
    final router = GoRouter.of(context);
    await ref.read(sessionProvider.notifier).logout();
    router.go(goTo);
  }

  Future<bool> _confirm(String title, String message, {String action = '继续'}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(action),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  /// 没有待上传、也没出错时一行都没有。
  List<Widget> _unsentRows(ThemeData theme) {
    final error = theme.colorScheme.error;
    // 行尾是文字按钮：4 + 按钮自带的 12，字正好停在页边距上。
    const buttonRow = EdgeInsets.only(left: LedgerLayout.pagePadding, right: 4);
    final rows = [
      if (_pending > 0)
        ListTile(
          key: const ValueKey('server-pending'),
          contentPadding: buttonRow,
          leading: const Icon(Icons.cloud_upload_outlined),
          title: Text('$_pending 笔等着上传'),
          subtitle: Text(_stillPending ? '还是没传上去，连上服务器会自动再试' : '连上服务器会自动补传'),
          trailing: TextButton(
            onPressed: _busy ? null : _flush,
            child: Text(_busy ? '正在上传…' : '立即上传'),
          ),
        ),
      if (_problem case final problem?)
        InlineError(
          message: problem.message,
          onRetry: problem.retry,
          padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding + 40, 8, LedgerLayout.pagePadding, 8),
        ),
      if (_failed.isNotEmpty) ...[
        ListTile(
          key: const ValueKey('server-failed'),
          contentPadding: buttonRow,
          leading: Icon(Icons.error_outline, color: error),
          title: Text('${_failed.length} 笔没传上去', style: TextStyle(color: error)),
          subtitle: Text(_failed.any((e) => e.draft != null) ? '服务器没收下，点一笔改好再记' : '服务器没收下'),
          trailing: TextButton(onPressed: _askClearFailed, child: const Text('清除')),
        ),
        for (final failure in _failed) _FailedRow(failure: failure, onRedo: () => _redo(failure)),
      ],
    ];
    return rows.isEmpty ? rows : [...rows, const Divider(height: LedgerLayout.groupGap)];
  }

  /// 服务端有新版时的提示（只给管理员看：升级是 NAS 上的事）。服务端定期自己查
  /// GitHub（modules/system.js），这里只是把结果说出来；老服务端没这个接口就不提。
  List<Widget> _serverUpdateRows(ThemeData theme, bool isAdmin) {
    if (!isAdmin) return const [];
    final info = ref.watch(serverUpdateProvider).valueOrNull;
    if (info?.hasUpdate != true) return const [];
    return [
      ListTile(
        leading: Icon(Icons.cloud_download_outlined, color: theme.colorScheme.primary),
        title: Text('服务端有新版本 ${info!.latestVersion}'),
        subtitle: const Text('在 NAS 上执行：docker compose pull && docker compose up -d；挂了 watchtower（见 deploy/）的会自动升级'),
      ),
      const Divider(height: LedgerLayout.groupGap),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = ref.watch(sessionProvider);
    final unsent = _pending + _failed.length;

    return Scaffold(
      appBar: AppBar(title: const Text('服务器与账号')),
      body: ReadableListView(
        maxWidth: 720,
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          ..._serverUpdateRows(theme, session?.me.isAdmin ?? false),
          ..._unsentRows(theme),
          ListTile(
            leading: const Icon(Icons.dns_outlined),
            title: const Text('服务器地址'),
            subtitle: Text(session?.baseUrl ?? '未连接'),
          ),
          ListTile(
            leading: const Icon(Icons.person_outline),
            title: const Text('当前成员'),
            subtitle: Text(
              session == null
                  ? '未登录'
                  : '${session.me.label} · @${session.me.username}'
                        '${session.me.isAdmin ? ' · 管理员' : ''}',
            ),
          ),
          const Divider(height: LedgerLayout.groupGap),
          ListTile(
            leading: const Icon(Icons.lock_outline),
            title: const Text('修改密码'),
            subtitle: const Text('手机丢了就改，别的设备都会退出'),
            trailing: const Icon(Icons.chevron_right, size: 20),
            onTap: _changePassword,
          ),
          ListTile(
            leading: const Icon(Icons.swap_horiz),
            title: const Text('切换服务器'),
            subtitle: const Text('会退出当前登录，并回到连接向导'),
            trailing: const Icon(Icons.chevron_right, size: 20),
            onTap: () async {
              final lost = unsent > 0 ? '，还没传上去的 $unsent 笔也会清掉' : '';
              if (await _confirm('切换服务器？', '当前账号会退出登录，本地缓存会清空$lost。')) {
                await _logout(goTo: '/connect');
              }
            },
          ),
          ListTile(
            leading: Icon(Icons.logout, color: theme.colorScheme.error),
            title: Text(
              '退出登录',
              style: TextStyle(color: theme.colorScheme.error),
            ),
            onTap: () async {
              if (unsent > 0 && !await _confirm('还有 $unsent 笔没传上去', '退出登录会清掉它们，确定吗？')) {
                return;
              }
              await _logout(goTo: '/login');
            },
          ),
        ],
      ),
    );
  }
}

/// 服务器没收下的一笔：记的什么、多少钱、什么时候、为什么没收。
class _FailedRow extends ConsumerWidget {
  const _FailedRow({required this.failure, required this.onRedo});

  final OutboxFailure failure;
  final VoidCallback onRedo;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final tx = failure.draft;
    final names = [
      shopLabel(tx?.merchant),
      ref.watch(ledgerProvider).valueOrNull?.category(tx?.categoryId)?.name,
      tx?.note,
      tx?.typeLabel,
    ];
    return ListTile(
      key: ValueKey('failed-${failure.clientId}'),
      // 和上面那行的字对齐（图标 24 + 间距 16）。
      contentPadding: const EdgeInsets.only(left: LedgerLayout.pagePadding + 40, right: LedgerLayout.pagePadding),
      title: Text(
        names.firstWhere((e) => e != null && e.isNotEmpty, orElse: () => null) ?? '一处改动',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: '${Dates.dateTimeLabel(tx?.occurredAt ?? failure.at)} · '),
            TextSpan(text: failure.message, style: TextStyle(color: theme.colorScheme.error)),
          ],
        ),
      ),
      trailing: tx == null
          ? null
          : Text(Money.format(tx.amountCents, currency: tx.currency), style: theme.textTheme.bodyMedium),
      onTap: tx == null ? null : onRedo,
    );
  }
}

/// 改密码：校验和提交都在弹层里做，出了错写在那一格下面、填好的不丢，改好了才关。
class _ChangePasswordSheet extends ConsumerStatefulWidget {
  const _ChangePasswordSheet();

  @override
  ConsumerState<_ChangePasswordSheet> createState() => _ChangePasswordSheetState();
}

class _ChangePasswordSheetState extends ConsumerState<_ChangePasswordSheet> {
  final _old = TextEditingController();
  final _new = TextEditingController();
  bool _busy = false;
  String? _oldError;
  String? _newError;
  String? _error;

  @override
  void dispose() {
    _old.dispose();
    _new.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _error = null;
      _oldError = _old.text.isEmpty ? '填一下现在用的密码' : null;
      _newError = _new.text.length < 6 ? '新密码至少 6 位' : null;
      _busy = _oldError == null && _newError == null;
    });
    if (!_busy) return;
    final navigator = Navigator.of(context);
    try {
      await ref.read(sessionProvider.notifier).changePassword(oldPassword: _old.text, newPassword: _new.text);
      TextInput.finishAutofillContext(); // 密码管理器里存的那份跟着换
      navigator.pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (e is ApiException && e.code == 'invalid_credentials') {
          _oldError = e.message;
        } else {
          _error = describeError(e);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) => AutofillGroup(
    onDisposeAction: AutofillContextAction.cancel,
    child: ManageSheet(
      title: '修改密码',
      busy: _busy,
      error: _error,
      onSubmit: _submit,
      children: [
        ManageField(
          label: '当前密码',
          child: PasswordField(
            controller: _old,
            autofocus: true,
            autofillHints: const [AutofillHints.password],
            textInputAction: TextInputAction.next,
            errorText: _oldError,
          ),
        ),
        ManageField(
          label: '新密码',
          child: PasswordField(
            controller: _new,
            autofillHints: const [AutofillHints.newPassword],
            textInputAction: TextInputAction.done,
            hintText: '至少 6 位',
            errorText: _newError,
            onSubmitted: (_) => _submit(),
          ),
        ),
      ],
    ),
  );
}
