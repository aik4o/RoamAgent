import 'package:flutter/material.dart';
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
  final BridgeController _controller = BridgeController();
  final AppSettings _settings = AppSettings();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings.load();
    _controller.restoreSavedHost();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _controller.hostConfig != null &&
        _controller.status != ConnectionStatus.connected) {
      _controller.connect(manual: true);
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
