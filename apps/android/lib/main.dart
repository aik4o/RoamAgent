import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'screens/connect_screen.dart';
import 'screens/workspace_home_screen.dart';
import 'services/app_settings.dart';
import 'services/app_updater.dart';
import 'services/bridge_controller.dart';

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
  final BridgeController _controller = BridgeController();
  final AppSettings _settings = AppSettings();
  bool _updateCheckScheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings.load();
    _initSessionAndPairing();
    _scheduleStartupUpdateCheck();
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

    if (initialUri != null && initialUri.trim().isNotEmpty) {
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
              : WorkspaceHomeScreen(controller: _controller, settings: _settings),
        );
      },
    );
  }
}
