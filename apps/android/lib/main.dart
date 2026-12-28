import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'screens/connect_screen.dart';
import 'screens/workspace_home_screen.dart';
import 'services/app_settings.dart';
import 'services/app_updater.dart';
import 'services/bridge_controller.dart';
import 'services/conversation_alerts.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AgentBridgeApp());
}

class AgentBridgeApp extends StatefulWidget {
  const AgentBridgeApp({super.key});

  @override
  State<AgentBridgeApp> createState() => _AgentBridgeAppState();
}

class _AgentBridgeAppState extends State<AgentBridgeApp> with WidgetsBindingObserver {
  static const _deviceChannel = MethodChannel('agent_bridge/device');
  final GlobalKey<ScaffoldMessengerState> _messengerKey = GlobalKey<ScaffoldMessengerState>();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final _workspace = GlobalKey<WorkspaceHomeScreenState>();
  final BridgeController _controller = BridgeController();
  final AppSettings _settings = AppSettings();
  bool _updateCheckScheduled = false;
  bool _ready = false;
  bool _background = false;
  bool _asked = false;
  int _tap = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller.alerts.onAlert = _showAlert;
    _controller.addListener(_syncAlerts);
    _settings.addListener(_syncAlerts);
    _settings.load();
    _initSessionAndPairing();
    _scheduleStartupUpdateCheck();
  }

  Future<void> _showAlert(AlertTarget target, AlertKind kind) async {
    final agent = switch (target.agent) {
      'codex' => 'Codex',
      'antigravity' || 'antigravity-cli' => '反重力',
      'deepseek-harness' => 'DeepSeek',
      'claude-code' => 'Claude Code',
      _ => 'AgentBridge',
    };
    try {
      await _deviceChannel.invokeMethod<void>('conversationAlert', {
        'target': encodeTarget(target), 'title': kind.title, 'agent': agent,
      });
    } on PlatformException {
      // Revoking notifications must not interrupt the live connection.
    } on MissingPluginException {
      return;
    }
  }

  void _syncAlerts() {
    final foreground = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (!_asked && foreground && _controller.isWsConnected) {
      _asked = true;
      unawaited(_settings.checkAlerts(askOnce: true));
    }
    final enable = _settings.backgroundConnection && _settings.alertsAllowed && _controller.hostConfig != null;
    if (enable == _background || (enable && !foreground)) return;
    _background = enable;
    unawaited(_setBackground(enable));
  }

  Future<void> _setBackground(bool enable) async {
    try {
      if (await _deviceChannel.invokeMethod<bool>('backgroundConnection', enable) == true) return;
    } on MissingPluginException {
      return;
    } on PlatformException {
      // Let the user retry if Android refuses the foreground service.
    }
    if (!mounted || !enable || !_background) return;
    await _settings.setBackgroundConnection(false);
    _messengerKey.currentState?.showSnackBar(const SnackBar(content: Text('后台持续连接启动失败，请检查通知权限')));
  }

  Future<AlertTarget?> _takeAlert() async {
    try {
      return parseTarget(await _deviceChannel.invokeMethod<String>('takeConversation'));
    } catch (_) {
      return null;
    }
  }

  Future<void> _openAlert(AlertTarget target) async {
    final tap = ++_tap;
    try {
      final session = await _controller.resolveAlert(target);
      if (!mounted || tap != _tap) return;
      if (session == null) throw StateError('Unavailable');
      _navigatorKey.currentState?.popUntil((route) => route.isFirst);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || tap != _tap || _controller.hostConfig?.id != target.host) return;
      final screen = _workspace.currentState;
      if (screen == null) throw StateError('Unavailable');
      await screen.openNotification(session);
    } catch (_) {
      if (mounted && tap == _tap) {
        _messengerKey.currentState?.showSnackBar(
          const SnackBar(content: Text('暂时无法打开这条对话，请检查电脑连接或对话是否仍存在')),
        );
      }
    }
  }

  void _scheduleStartupUpdateCheck() {
    if (_updateCheckScheduled) return;
    _updateCheckScheduled = true;
    Future<void>.delayed(const Duration(seconds: 3), () {
      final ctx = _navigatorKey.currentContext;
      if (mounted && ctx != null && ctx.mounted) {
        AppUpdater.checkAndPromptIfAvailable(ctx);
      }
    });
  }

  Future<void> _initSessionAndPairing() async {
    _deviceChannel.setMethodCallHandler((call) async {
      if (call.method == 'onConversationTap' && _ready) {
        final target = await _takeAlert();
        if (target != null) await _openAlert(target);
      }
      if (call.method == 'onPairingUri') {
        final uri = call.arguments?.toString().trim();
        if (uri != null && uri.isNotEmpty) {
          await _handlePairingUri(uri);
        }
      }
    });

    String? initialUri;
    try {
      initialUri = await _deviceChannel.invokeMethod<String>('getInitialPairingUri');
    } catch (_) {}

    _ready = true;
    final target = await _takeAlert();
    if (target != null) {
      await _controller.restoreSavedHost(autoConnect: false);
      await _openAlert(target);
    } else if (initialUri != null && initialUri.trim().isNotEmpty) {
      await _controller.restoreSavedHost(autoConnect: false);
      await _handlePairingUri(initialUri.trim());
    } else {
      await _controller.restoreSavedHost();
    }
  }

  Future<void> _handlePairingUri(String uri) async {
    try {
      await _controller.pairWithQrString(uri);
      _messengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('已直接配对并连接到 ${_controller.hostConfig?.hostName ?? "主机"}')),
      );
    } catch (e) {
      _messengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('自动配对失败: $e')),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncAlerts();
      if (_asked) unawaited(_settings.checkAlerts());
    }
    if (state == AppLifecycleState.resumed && _controller.hostConfig != null) {
      _controller.onAppResumed();
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _settings.flushInputDrafts();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _deviceChannel.setMethodCallHandler(null);
    _controller.removeListener(_syncAlerts);
    _settings.removeListener(_syncAlerts);
    _controller.dispose();
    _settings.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([_controller, _settings]),
      builder: (context, _) {
        return MaterialApp(
          navigatorKey: _navigatorKey,
          scaffoldMessengerKey: _messengerKey,
          title: 'AgentBridge',
          debugShowCheckedModeBanner: false,
          themeMode: _settings.themeMode,
          theme: ThemeData(
            colorSchemeSeed: const Color(0xFF2563EB),
            useMaterial3: true,
          ),
          darkTheme: ThemeData(
            colorSchemeSeed: const Color(0xFF3B82F6),
            brightness: Brightness.dark,
            useMaterial3: true,
          ),
          home: _controller.hostConfig == null
              ? ConnectScreen(controller: _controller)
              : WorkspaceHomeScreen(key: _workspace, controller: _controller, settings: _settings),
        );
      },
    );
  }
}
