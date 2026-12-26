import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'screens/connect_screen.dart';
import 'screens/workspace_home_screen.dart';
import 'services/app_settings.dart';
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
  final BridgeController _controller = BridgeController();
  final AppSettings _settings = AppSettings();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings.load();
    _initSessionAndPairing();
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
