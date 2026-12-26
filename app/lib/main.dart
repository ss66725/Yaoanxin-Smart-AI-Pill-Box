import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'pages/root_shell.dart';
import 'services/reminder_notification_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final appState = AppState(notifications: LocalReminderNotificationBackend());
  // 正式启动：首页每 3 秒轮询 dashboard，到点提醒/按下按钮后的“已服用”/漏服才能弹本地通知。
  appState.autoRefreshEnabled = true;
  await appState.load();
  runApp(MedboxApp(appState: appState));
}

/// AI 智能药盒 App：Material 3 中文界面，连接局域网 medbox-gateway。
class MedboxApp extends StatelessWidget {
  const MedboxApp({super.key, required this.appState});

  final AppState appState;

  @override
  Widget build(BuildContext context) {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF0E7C66),
    );
    return MaterialApp(
      title: 'AI 智能药盒',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: colorScheme,
        appBarTheme: AppBarTheme(
          backgroundColor: colorScheme.surface,
          foregroundColor: colorScheme.onSurface,
          elevation: 0,
          scrolledUnderElevation: 2,
        ),
        cardTheme: const CardThemeData(margin: EdgeInsets.zero, elevation: 0),
        inputDecorationTheme: const InputDecorationTheme(
          border: OutlineInputBorder(),
        ),
        snackBarTheme: const SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
        ),
      ),
      locale: const Locale('zh', 'CN'),
      supportedLocales: const <Locale>[Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: RootShell(appState: appState),
    );
  }
}
