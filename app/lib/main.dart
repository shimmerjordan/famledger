import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/providers.dart';
import 'app/router.dart';
import 'app/system_bars.dart';
import 'app/theme.dart';
import 'app/theme_mode.dart';
import 'data/local/local_store.dart';
import 'data/local/secure_store.dart';
import 'data/repos/session_repo.dart';
import 'platform/web_fonts.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  goEdgeToEdge();

  // 网页版先把中文字体拉下来再画第一帧（原因见 warmUpCjkFallbackFonts），和开本地存储并行。
  final fontsReady = warmUpCjkFallbackFonts();
  // 会话先恢复好，路由的 redirect 才能是同步判断，启动不闪屏。
  final store = await LocalStore.open();
  final secure = await SecureStore.open();
  final sessionRepo = SessionRepo(secure: secure);
  await sessionRepo.restore();
  // 外观也先读好：深色的用户不该先看到一帧白的。
  final themeMode = await readThemeMode(store);
  await fontsReady;

  runApp(
    ProviderScope(
      overrides: [
        localStoreProvider.overrideWithValue(store),
        secureStoreProvider.overrideWithValue(secure),
        sessionRepoProvider.overrideWithValue(sessionRepo),
        themeModeProvider.overrideWith(() => ThemeModeController(themeMode)),
      ],
      child: const FamLedgerApp(),
    ),
  );
}

class FamLedgerApp extends ConsumerWidget {
  const FamLedgerApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => MaterialApp.router(
    title: '家账',
    debugShowCheckedModeBanner: false,
    theme: lightTheme,
    darkTheme: darkTheme,
    themeMode: ref.watch(themeModeProvider),
    routerConfig: ref.watch(routerProvider),
    builder: (_, child) => SystemBars(child: SnackBarBounds(child: child!)),
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
  );
}
