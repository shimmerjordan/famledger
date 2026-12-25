import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/repos/session_repo.dart';
import '../widgets/async_value_view.dart';
import 'auth_scaffold.dart';

/// 网页版是从哪个地址打开的 —— 网页就是服务器自己发的，多半也就是服务器的地址。装在手机上的没有。
final pageOriginProvider = Provider<String?>((_) => kIsWeb ? Uri.base.origin : null);

/// 第一步：告诉 App 你的服务器在哪。网页版头一次打开自己就连上了，走不到填地址这一步。
class ConnectPage extends ConsumerStatefulWidget {
  const ConnectPage({super.key});

  @override
  ConsumerState<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends ConsumerState<ConnectPage> {
  final TextEditingController _url = TextEditingController();
  bool _busy = false;
  String? _error;

  /// 正在替人连打开网页的那个地址。
  bool _auto = false;

  @override
  void initState() {
    super.initState();
    final stored = ref.read(sessionProvider.notifier).storedBaseUrl;
    final url = stored ?? ref.read(pageOriginProvider) ?? '';
    // 选中着：要换别的地址直接打字就行，不用先删。
    _url.value = TextEditingValue(
      text: url,
      selection: TextSelection(baseOffset: 0, extentOffset: url.length),
    );
    // 连过的是来「换个服务器」的，听人的。
    if (stored == null && url.isNotEmpty) {
      _auto = true;
      unawaited(_autoConnect());
    }
  }

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _connect();
    } catch (e) {
      if (mounted) setState(() => _error = describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect() async {
    final session = ref.read(sessionProvider.notifier);
    await session.connect(_url.text);
    if (mounted) context.go(session.needsSetup ? '/setup' : '/login');
  }

  /// 没连上（网页单独放在别处）不算错：地址留着，等人改。
  Future<void> _autoConnect() async {
    try {
      await _connect();
    } catch (_) {
      if (mounted) setState(() => _auto = false);
    }
  }

  /// 框底下那一句：空着说可以省什么；补全之后和写的不一样，就说会连到哪儿。
  String get _hint {
    final typed = _url.text.trim();
    if (typed.isEmpty) return '不用写 http:// 和端口，会自动补上';
    final url = SessionRepo.normalizeUrl(typed);
    return url.isEmpty || url == typed ? ' ' : '会连到 $url';
  }

  @override
  Widget build(BuildContext context) {
    if (_auto) {
      return AuthScaffold(
        title: '正在连接',
        subtitle: _url.text,
        children: const [LinearProgressIndicator()],
      );
    }
    return AuthScaffold(
      title: '连接你的家账服务器',
      subtitle: '填一次就好，之后这台设备会记住它。',
      children: [
        TextField(
          controller: _url,
          autofocus: true,
          keyboardType: TextInputType.url,
          autocorrect: false,
          textInputAction: TextInputAction.go,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _submit(),
          decoration: InputDecoration(
            labelText: '服务器地址',
            hintText: 'ledger.example.com',
            helperText: _hint,
            prefixIcon: const Icon(Icons.dns_outlined),
          ),
        ),
        const SizedBox(height: 16),
        FormError(_error),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('连接'),
        ),
      ],
    );
  }
}
