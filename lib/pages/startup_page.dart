import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:window_manager/window_manager.dart';

import '../common/widgets/app_header.dart';
import '../app.dart';
import '../common/theme.dart';
import '../common/widgets/log_upload_prompt_host.dart';
import '../storage/app_storage.dart';
import '../storage/flutter_credential_store.dart';
import '../services/app_runtime.dart';
import '../services/account_service.dart';
import '../services/app_log.dart';
import '../services/startup_directory.dart';

class StartupPage extends StatefulWidget {
  const StartupPage({required this.arguments, super.key});
  final List<String> arguments;

  @override
  State<StartupPage> createState() {
    AppLog.instance.trace(
      "lib/pages/startup_page.dart::StartupPage.createState",
    );
    return _StartupPageState();
  }
}

class _StartupPageState extends State<StartupPage> with WindowListener {
  final _navigator = GlobalKey<NavigatorState>();
  final _promptRoutes = LogUploadPromptObserver();
  final _sentryRoutes = SentryNavigatorObserver();
  AppRuntime? _runtime;
  AppRuntime? _pendingRuntime;
  AppStorage? _pendingStorage;
  Future<void>? _openWork, _closeWork;
  bool _closing = false;
  String? _directory;
  String? _error;
  bool _opening = false;
  ThemeMode _themeMode = ThemeMode.system;
  Color _seedColor = const Color(AppAppearance.defaultSeedColor);
  double _textScale = 1;
  bool _oledBlack = false;

  @override
  void initState() {
    AppLog.instance.trace(
      "lib/pages/startup_page.dart::_StartupPageState.initState",
    );

    super.initState();
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      windowManager.addListener(this);
    }
    unawaited(_open());
  }

  Future<void> _open([String? selected]) {
    AppLog.instance.trace(
      "lib/pages/startup_page.dart::_StartupPageState._open",
    );
    if (_closing || !mounted) return Future.value();
    return _openWork ??= AppLog.instance
        .runWithErrorScope(() async {
          AppLog.instance.trace(
            "lib/pages/startup_page.dart::_StartupPageState._open.closure#1",
          );

          if (_opening) return;
          setState(() {
            AppLog.instance.trace(
              "lib/pages/startup_page.dart::_StartupPageState._open.closure#1.closure#1",
            );

            _opening = true;
            _error = null;
          });
          AppStorage? candidate;
          var invalidDirectoryArgument = false;
          try {
            await _pendingStorage?.close();
            _pendingStorage = null;
            _pendingRuntime = null;
            if (selected != null) _directory = selected;
            if (_directory == null) {
              try {
                _directory = startupDataDirectory(widget.arguments);
              } on FormatException {
                invalidDirectoryArgument = true;
                rethrow;
              }
              _directory ??= (await getApplicationSupportDirectory()).path;
            }
            candidate = await AppStorage.open(_directory!);
            _pendingStorage = candidate;
            AppRuntime.applyLogSettings(candidate.state['settings'] as Map);
            // Validate persisted presentation values before leaving recovery UI.
            final appearance = AppAppearance(candidate);
            if (mounted) {
              setState(() {
                AppLog.instance.trace(
                  "lib/pages/startup_page.dart::_StartupPageState._open.closure#1.closure#2",
                );

                _themeMode = appearance.themeMode;
                _seedColor = appearance.seedColor;
                _textScale = appearance.textScale;
                _oledBlack = appearance.oledBlack;
              });
            }
            appearance.dispose();
            final runtime = AppRuntime(
              storage: candidate,
              secrets: FlutterCredentialStore(),
            );
            _pendingRuntime = runtime;
            await runtime.load();
            candidate = null;
            _pendingStorage = null;
            if (!mounted) {
              if (await runtime.close()) _pendingRuntime = null;
              return;
            }
            if (_closing) return;
            setState(() {
              AppLog.instance.trace(
                "lib/pages/startup_page.dart::_StartupPageState._open.closure#1.closure#3",
              );

              _runtime = runtime;
              _pendingRuntime = null;
            });
          } catch (error, stackTrace) {
            final expected =
                (error is StorageException &&
                    const {'directory', 'locked'}.contains(error.code)) ||
                invalidDirectoryArgument;
            if (!expected) {
              if (!AppLog.instance.errorWasRecorded(error)) {
                AppLog.instance.write(
                  AppLogLevel.error,
                  'startup',
                  '无法打开资料目录',
                  error: error,
                  stackTrace: stackTrace,
                  promptUser: true,
                );
              }
              AppLog.instance.requestUploadPrompt();
            }
            try {
              await candidate?.close();
              if (candidate != null) _pendingStorage = null;
              if (candidate != null) _pendingRuntime = null;
            } catch (cleanupError, cleanupStack) {
              AppLog.instance.write(
                AppLogLevel.warning,
                'startup',
                '启动失败后的资料清理未完成',
                error: cleanupError,
                stackTrace: cleanupStack,
                promptUser: false,
              );
            } finally {
              await AppLog.instance.flush();
            }
            if (mounted)
              setState(() {
                AppLog.instance.trace(
                  "lib/pages/startup_page.dart::_StartupPageState._open.closure#1.closure#4",
                );

                _error =
                    error is StorageException ||
                        error is FormatException ||
                        error is AccountException
                    ? error.toString()
                    : '无法打开资料目录，请检查目录权限后重试';
              });
          } finally {
            if (mounted)
              setState(() {
                AppLog.instance.trace(
                  "lib/pages/startup_page.dart::_StartupPageState._open.closure#1.closure#5",
                );

                _opening = false;
              });
          }
        })
        .whenComplete(() {
          AppLog.instance.trace(
            'lib/pages/startup_page.dart::_StartupPageState._open.closure#2',
          );
          _openWork = null;
        });
  }

  @override
  void onWindowClose() {
    AppLog.instance.trace(
      'lib/pages/startup_page.dart::_StartupPageState.onWindowClose',
    );
    if (_runtime?.requestExit != null) return;
    _pendingRuntime ??= _runtime;
    _runtime = null;
    unawaited(_closeStartup());
  }

  Future<void> _closeStartup() {
    AppLog.instance.trace(
      'lib/pages/startup_page.dart::_StartupPageState._closeStartup',
    );
    if (_closeWork != null) return _closeWork!;
    _closing = true;
    if (mounted)
      setState(() {
        AppLog.instance.trace(
          'lib/pages/startup_page.dart::_StartupPageState._closeStartup.closure#1',
        );
        _error = null;
      });
    return _closeWork = _finishStartupClose().whenComplete(() {
      AppLog.instance.trace(
        'lib/pages/startup_page.dart::_StartupPageState._closeStartup.closure#2',
      );
      _closeWork = null;
      if (mounted)
        setState(() {
          AppLog.instance.trace(
            'lib/pages/startup_page.dart::_StartupPageState._closeStartup.closure#2.closure#1',
          );
        });
    });
  }

  Future<void> _finishStartupClose() async {
    AppLog.instance.trace(
      'lib/pages/startup_page.dart::_StartupPageState._finishStartupClose',
    );
    try {
      await _openWork;
      final runtime = _pendingRuntime;
      if (runtime != null && !await runtime.close()) {
        throw StateError(runtime.lifecycleError ?? '退出未完成');
      }
      await _pendingStorage?.close();
      _pendingStorage = null;
      await windowManager.setPreventClose(false);
      await windowManager.close();
    } catch (_) {
      try {
        await windowManager.setPreventClose(true);
      } finally {
        if (mounted)
          setState(() {
            AppLog.instance.trace(
              'lib/pages/startup_page.dart::_StartupPageState._finishStartupClose.closure#1',
            );
            _error = '退出未完成，请重试退出';
          });
      }
    }
  }

  Future<void> _choose() {
    AppLog.instance.trace(
      "lib/pages/startup_page.dart::_StartupPageState._choose",
    );
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/pages/startup_page.dart::_StartupPageState._choose.closure#1",
      );

      try {
        final value = await FilePicker.getDirectoryPath(dialogTitle: '选择资料目录');
        if (value != null && mounted) await _open(value);
      } catch (error, stack) {
        if (!AppLog.instance.errorWasRecorded(error)) {
          AppLog.instance.write(
            AppLogLevel.error,
            'startup',
            'Choosing profile directory failed',
            error: error,
            stackTrace: stack,
            promptUser: true,
          );
        }
        if (mounted)
          setState(() {
            AppLog.instance.trace(
              "lib/pages/startup_page.dart::_StartupPageState._choose.closure#1.closure#1",
            );
            _error = '无法选择资料目录，请重试';
          });
      }
    });
  }

  @override
  void dispose() {
    AppLog.instance.trace(
      "lib/pages/startup_page.dart::_StartupPageState.dispose",
    );

    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      windowManager.removeListener(this);
    }
    _promptRoutes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    AppLog.instance.trace(
      "lib/pages/startup_page.dart::_StartupPageState.build",
    );

    if (_runtime case final runtime?) return MyApp(runtime: runtime);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'XMPlus',
      navigatorKey: _navigator,
      navigatorObservers: [_promptRoutes, _sentryRoutes],
      initialRoute: '/startup/recovery',
      theme: getThemeData(
        seedColor: _seedColor,
        brightness: Brightness.light,
        oledBlack: _oledBlack,
      ),
      darkTheme: getThemeData(
        seedColor: _seedColor,
        brightness: Brightness.dark,
        oledBlack: _oledBlack,
      ),
      themeMode: _themeMode,
      builder: (context, child) {
        AppLog.instance.trace(
          "lib/pages/startup_page.dart::_StartupPageState.build.closure#1",
        );
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: AppTextScaler(
              MediaQuery.textScalerOf(context),
              _textScale,
            ),
          ),
          child: ListenableBuilder(
            listenable: _promptRoutes,
            builder: (context, _) {
              AppLog.instance.trace(
                "lib/pages/startup_page.dart::_StartupPageState.build.closure#1.closure#1",
              );
              return LogUploadPromptHost(
                navigatorKey: _navigator,
                canShow: () {
                  AppLog.instance.trace(
                    "lib/pages/startup_page.dart::_StartupPageState.build.closure#1.closure#1.closure#1",
                  );
                  return !_opening && _error != null && !_promptRoutes.hasPopup;
                },
                exportCurrent: true,
                child: child!,
              );
            },
          ),
        );
      },
      routes: {
        '/startup/recovery': (_) {
          AppLog.instance.trace(
            "lib/pages/startup_page.dart::_StartupPageState.build.closure#2",
          );
          return Scaffold(
            appBar: usesWindowHeader
                ? const AppHeader(title: Text('XMPlus'), showBrand: true)
                : null,
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_opening || (_closing && _closeWork != null))
                          const CircularProgressIndicator(),
                        if (_error != null) ...[
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: 16),
                          if (_directory != null) SelectableText(_directory!),
                          const SizedBox(height: 16),
                          Wrap(
                            spacing: 12,
                            runSpacing: 12,
                            alignment: WrapAlignment.center,
                            children: [
                              FilledButton(
                                onPressed: _opening
                                    ? null
                                    : () {
                                        AppLog.instance.trace(
                                          "lib/pages/startup_page.dart::_StartupPageState.build.closure#2.closure#1",
                                        );
                                        if (_closing) {
                                          unawaited(_closeStartup());
                                        } else {
                                          unawaited(_open());
                                        }
                                      },
                                child: Text(_closing ? '重试退出' : '重试'),
                              ),
                              if (!_closing)
                                OutlinedButton(
                                  onPressed: _opening ? null : _choose,
                                  child: const Text('选择其他资料目录'),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      },
    );
  }
}
