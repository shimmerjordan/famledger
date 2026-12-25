import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../widgets/widgets.dart';
import 'auth_scaffold.dart';

class LoginPage extends ConsumerStatefulWidget {
  const LoginPage({super.key});

  @override
  ConsumerState<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends ConsumerState<LoginPage> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_checkSetup());
  }

  /// 连过的服务器会直接落到这页，不再经过「连接」那一步，而初始化状态只在那一步查：
  /// 服务器换了个还没初始化的库（重新部署、清了数据目录）时，就会停在一个谁都登不进去的
  /// 登录页。所以这里再问一次，没初始化就转去首启向导；连不上就照旧留在这页，报错等点「登录」时再给。
  /// 只探测不落盘：问的途中用户换了服务器，晚回来的结果不能把地址写回去。
  Future<void> _checkSetup() async {
    final bool? needsSetup;
    try {
      needsSetup = await ref.read(sessionProvider.notifier).probeSetup();
    } catch (_) {
      return;
    }
    if (!mounted || needsSetup == null) return;
    if (needsSetup) {
      context.go('/setup');
    } else {
      setState(() {}); // 标题换成「登录「家庭名」」
    }
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (_username.text.trim().isEmpty || _password.text.isEmpty) {
      setState(() => _error = '用户名和密码都要填。');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(sessionProvider.notifier).login(
        _username.text.trim(),
        _password.text,
      );
      // 登成了才让密码管理器存。
      TextInput.finishAutofillContext();
      if (!mounted) return;
      // 登回来了，「登录已过期」那句话就不用再说了。
      ref.read(sessionNoticeProvider.notifier).state = null;
      context.go('/home');
    } catch (e) {
      if (mounted) setState(() => _error = describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final server = ref.read(sessionProvider.notifier).storedBaseUrl ?? '';
    final household = ref.read(sessionProvider.notifier).householdName;
    // 为什么又回到了登录页（令牌过期）：中性的一句话，不是错误。
    final notice = ref.watch(sessionNoticeProvider);
    return AuthScaffold(
      title: household == null ? '登录' : '登录「$household」',
      credentials: true,
      subtitle: server.isEmpty ? null : server,
      footer: Column(
        children: [
          TextButton(
            onPressed: () => context.go('/connect'),
            child: const Text('换个服务器'),
          ),
          Text(
            '忘记密码请让家里的管理员在「成员」里重置。',
            style: theme.textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ],
      ),
      children: [
        if (notice != null && notice.isNotEmpty) ...[
          Row(
            key: const ValueKey('login-notice'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline, size: 18, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  notice,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
        ],
        TextField(
          controller: _username,
          autofocus: true,
          autocorrect: false,
          autofillHints: const [AutofillHints.username],
          textInputAction: TextInputAction.next,
          decoration: const InputDecoration(
            labelText: '用户名',
            prefixIcon: Icon(Icons.person_outline),
          ),
        ),
        const SizedBox(height: 12),
        PasswordField(
          controller: _password,
          labelText: '密码',
          prefixIcon: const Icon(Icons.lock_outline),
          autofillHints: const [AutofillHints.password],
          textInputAction: TextInputAction.go,
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 20),
        FormError(_error),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('登录'),
        ),
      ],
    );
  }
}
