import 'package:buzzing/provider/app_state_provider.dart';
import 'package:buzzing/provider/im_provider.dart';

import 'dart:async';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/res/theme.dart';
import 'package:buzzing/utils/platform.dart';
import 'package:buzzing/utils/window_placement.dart';
import 'package:buzzing/widget/app_view.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:buzzing/router/router.dart';
import 'package:window_manager/window_manager.dart';

class BuzzingApp extends ConsumerStatefulWidget {
  const BuzzingApp({super.key, required this.channel});

  final WindowMethodChannel channel;

  @override
  ConsumerState<BuzzingApp> createState() => _BuzzingAppState();
}

class _BuzzingAppState extends ConsumerState<BuzzingApp> with WindowListener {
  Timer? _windowSaveTimer;

  @override
  void initState() {
    super.initState();
    // 全局未读数变化 → 原生 app badge（FlutterAppBadger 调用保持注释，仅接线）
    ref.read(imProvider).onBadgeChanged = ref
        .read(appControllerProvider)
        .showBadge;
    if (isDesktop) {
      windowManager.addListener(this);
      windowManager.setPreventClose(true);
    }
  }

  @override
  void dispose() {
    _windowSaveTimer?.cancel();
    if (isDesktop) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  void _scheduleWindowSave() {
    if (!isDesktop) return;
    _windowSaveTimer?.cancel();
    _windowSaveTimer = Timer(
      const Duration(milliseconds: 600),
      () => WindowPlacement.save(),
    );
  }

  @override
  void onWindowResized() => _scheduleWindowSave();

  @override
  void onWindowMoved() => _scheduleWindowSave();

  @override
  void onWindowMaximize() => _scheduleWindowSave();

  @override
  void onWindowUnmaximize() => _scheduleWindowSave();

  @override
  void onWindowEnterFullScreen() => _scheduleWindowSave();

  @override
  void onWindowLeaveFullScreen() => _scheduleWindowSave();

  @override
  void onWindowClose() async {
    if (!isDesktop) return;
    _windowSaveTimer?.cancel();
    await WindowPlacement.save();
    final app = ref.read(appControllerProvider);
    await app.destroyAllSubWindows();
    await windowManager.setPreventClose(false);
    await windowManager.close();
    super.onWindowClose();
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    final appState = ref.watch(appStateProvider);
    final themeMode = switch (appState.theme) {
      1 => ThemeMode.light,
      2 => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    if (isDesktop) {
      widget.channel.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'meeting_end':
            break;
          case 'meeting_incomming':
            break;
          case 'webview_end':
            break;
        }
      });
    }

    return TranslationProvider(
      child: AppView(
        builder: ((locale, builder) => MaterialApp.router(
          debugShowCheckedModeBanner: true,
          routerConfig: router,
          builder: builder,
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: themeMode,
          localizationsDelegates: [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            FlutterQuillLocalizations.delegate,
          ],
          locale: locale,
          supportedLocales: [
            const Locale('zh', 'CN'),
            const Locale('en', 'US'),
          ],
        )),
      ),
    );
  }
}
