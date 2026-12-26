import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/api/api_client.dart';
import '../import/import_providers.dart';
import '../widgets/widgets.dart';
import 'auth_scaffold.dart';

/// 服务器上还没有任何用户时的第一次初始化。
class SetupPage extends ConsumerStatefulWidget {
  const SetupPage({super.key});

  @override
  ConsumerState<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends ConsumerState<SetupPage> {
  final _household = TextEditingController(text: '我们家');
  final _displayName = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _setupToken = TextEditingController();
  final _tokenFocus = FocusNode();

  bool _busy = false;

  /// 服务器设了初始化口令（`SETUP_TOKEN`）。没设的占多数，所以等它真要了才亮出那一格。
  bool _needToken = false;
  String? _error;

  @override
  void dispose() {
    _household.dispose();
    _displayName.dispose();
    _username.dispose();
    _password.dispose();
    _setupToken.dispose();
    _tokenFocus.dispose();
    super.dispose();
  }

  String? _validate() {
    if (_household.text.trim().isEmpty) return '给这个家起个名字吧。';
    if (_displayName.text.trim().isEmpty) return '填一下家里人怎么称呼你。';
    if (_username.text.trim().length < 2) return '用户名至少 2 个字符。';
    if (_password.text.length < 6) return '密码至少 6 位。';
    return null;
  }

  Future<void> _submit() async {
    if (_busy) return;
    final invalid = _validate();
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(sessionProvider.notifier).setup(
        householdName: _household.text.trim(),
        username: _username.text.trim(),
        password: _password.text,
        displayName: _displayName.text.trim(),
        setupToken: _setupToken.text.trim(),
      );
      TextInput.finishAutofillContext();
      if (mounted) context.go('/home');
    } catch (e) {
      if (mounted) _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 从别的服务器搬过来：装它的导出文件，不用另建账号。
  Future<void> _importOld() async {
    if (_busy) return;
    final file = await ref.read(packageFilePickerProvider)();
    if (file == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(sessionProvider.notifier).importAtSetup(file.bytes, setupToken: _setupToken.text.trim());
      ref.read(sessionNoticeProvider.notifier).state = '数据导入好了，用原来的账号密码登录';
      if (mounted) context.go('/login');
    } catch (e) {
      if (mounted) _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _fail(Object e) {
    // 403 只有一种来由：口令没给或者不对。别的都填好了，把那一格亮出来接着填就行。
    if (e is! ApiException || e.status != 403) {
      setState(() => _error = describeError(e));
      return;
    }
    setState(() {
      _error = _needToken ? '初始化口令不对，看看服务器上设的 SETUP_TOKEN。' : '这台服务器设了初始化口令，填上再试。';
      _needToken = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _tokenFocus.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) => AuthScaffold(
    title: '建立你们家的账本',
    credentials: true,
    subtitle: '你是管理员，家里其他人之后在「成员」里加。',
    footer: TextButton(
      onPressed: () => context.go('/connect'),
      child: const Text('换个服务器'),
    ),
    children: [
      TextField(
        controller: _household,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(
          labelText: '家庭名称',
          prefixIcon: Icon(Icons.home_outlined),
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _displayName,
        autofocus: true,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(
          labelText: '你的称呼',
          hintText: '妈妈、爸爸、外婆…',
          prefixIcon: Icon(Icons.person_outline),
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _username,
        autocorrect: false,
        autofillHints: const [AutofillHints.newUsername],
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(
          labelText: '登录用户名',
          hintText: '建议用拼音',
          prefixIcon: Icon(Icons.badge_outlined),
        ),
      ),
      const SizedBox(height: 12),
      PasswordField(
        controller: _password,
        labelText: '密码',
        hintText: '至少 6 位',
        prefixIcon: const Icon(Icons.lock_outline),
        autofillHints: const [AutofillHints.newPassword],
        textInputAction: TextInputAction.go,
        onSubmitted: (_) => _submit(),
      ),
      if (_needToken) ...[
        const SizedBox(height: 12),
        PasswordField(
          controller: _setupToken,
          focusNode: _tokenFocus,
          what: '口令',
          labelText: '初始化口令',
          helperText: '装服务器时设的 SETUP_TOKEN',
          prefixIcon: const Icon(Icons.key_outlined),
          textInputAction: TextInputAction.go,
          onSubmitted: (_) => _submit(),
        ),
      ],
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
            : const Text('创建家庭'),
      ),
      const SizedBox(height: 8),
      TextButton(
        key: const ValueKey('setup-import'),
        onPressed: _busy ? null : _importOld,
        child: const Text('从旧服务器搬过来：导入导出文件'),
      ),
    ],
  );
}
