import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppSettings extends ChangeNotifier {
  static const _kThemeMode = 'ab_setting_theme_mode';
  static const _kKeepScreenOn = 'ab_setting_keep_screen_on';
  static const _kBackground = 'ab_background_connection';
  static const _kAskedAlerts = 'ab_asked_notifications';
  static const _kAutoExpandReasoning = 'ab_setting_auto_expand_reasoning';
  static const _kMessagePageSize = 'ab_setting_message_page_size';
  static const _kDefaultAgentId = 'ab_setting_default_agent_id';
  static const _kVoiceLanguage = 'ab_setting_voice_language';
  static const _kCollapsedWorkspaces = 'ab_setting_collapsed_workspaces';
  static const _kSidebarSortMode = 'ab_setting_sidebar_sort_mode';
  static const _kInputDrafts = 'ab_setting_input_drafts_v1';
  static const _maxStoredDrafts = 200;

  static const _deviceChannel = MethodChannel('agent_bridge/device');

  ThemeMode _themeMode = ThemeMode.system;
  ThemeMode get themeMode => _themeMode;

  bool _keepScreenOn = false;
  bool get keepScreenOn => _keepScreenOn;

  bool _background = false;
  bool get backgroundConnection => _background;
  bool _alertsAllowed = false;
  bool get alertsAllowed => _alertsAllowed;
  bool _requested = false;

  Future<void> checkAlerts({bool askOnce = false}) async {
    if (_requested) return;
    _requested = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final ask = askOnce && !(prefs.getBool(_kAskedAlerts) ?? false);
      final enabled = await _deviceChannel.invokeMethod<bool>(ask ? 'allowAlerts' : 'alertsAllowed') ?? false;
      if (ask) await prefs.setBool(_kAskedAlerts, true);
      if (_alertsAllowed != enabled) {
        _alertsAllowed = enabled;
        notifyListeners();
      }
    } on MissingPluginException {
      // Platform notifications are optional.
    } on PlatformException {
      return;
    } finally {
      _requested = false;
    }
  }

  Future<void> openAlertSettings() => _deviceChannel.invokeMethod<void>('alertSettings');

  Future<void> setBackgroundConnection(bool enabled) async {
    _background = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kBackground, enabled);
  }

  bool _autoExpandReasoning = false;
  bool get autoExpandReasoning => _autoExpandReasoning;

  int _messagePageSize = 25;
  int get messagePageSize => _messagePageSize;

  String _defaultAgentId = '';
  String get defaultAgentId => _defaultAgentId;

  String _voiceLanguage = 'auto';
  String get voiceLanguage => _voiceLanguage;

  Set<String> _collapsedWorkspaces = <String>{};
  bool isWorkspaceCollapsed(String key) => _collapsedWorkspaces.contains(key);

  String _sidebarSortMode = 'project';
  String get sidebarSortMode => _sidebarSortMode;

  final Map<String, String> _inputDrafts = <String, String>{};
  bool _draftsLoaded = false;
  bool get draftsLoaded => _draftsLoaded;
  bool _draftsDirty = false;
  Timer? _draftPersistTimer;

  String inputDraftFor(String key) => _inputDrafts[key] ?? '';

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final themeStr = prefs.getString(_kThemeMode) ?? 'system';
    _themeMode = switch (themeStr) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    _keepScreenOn = prefs.getBool(_kKeepScreenOn) ?? false;
    _background = prefs.getBool(_kBackground) ?? false;
    _autoExpandReasoning = prefs.getBool(_kAutoExpandReasoning) ?? false;
    _messagePageSize = (prefs.getInt(_kMessagePageSize) ?? 25).clamp(10, 100);
    _defaultAgentId = prefs.getString(_kDefaultAgentId) ?? '';
    _voiceLanguage = prefs.getString(_kVoiceLanguage) ?? 'auto';
    _collapsedWorkspaces = (prefs.getStringList(_kCollapsedWorkspaces) ?? const <String>[]).toSet();
    final sortRaw = prefs.getString(_kSidebarSortMode) ?? 'project';
    _sidebarSortMode = sortRaw == 'recent' ? 'recent' : 'project';
    final draftsRaw = prefs.getString(_kInputDrafts);
    if (draftsRaw != null && draftsRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(draftsRaw);
        if (decoded is Map) {
          final loaded = <String, String>{};
          decoded.forEach((k, v) {
            final key = k.toString();
            final val = v?.toString() ?? '';
            if (key.isNotEmpty && val.isNotEmpty) {
              loaded[key] = val;
            }
          });
          // Preserve any drafts typed before load() completed
          for (final entry in _inputDrafts.entries) {
            loaded[entry.key] = entry.value;
          }
          _inputDrafts
            ..clear()
            ..addAll(loaded);
        }
      } catch (_) {}
    }
    _draftsLoaded = true;
    await _applyKeepScreenOn(_keepScreenOn);
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    final val = switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      ThemeMode.system => 'system',
    };
    await prefs.setString(_kThemeMode, val);
  }

  Future<void> setKeepScreenOn(bool enabled) async {
    _keepScreenOn = enabled;
    notifyListeners();
    await _applyKeepScreenOn(enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kKeepScreenOn, enabled);
  }

  Future<void> setAutoExpandReasoning(bool enabled) async {
    _autoExpandReasoning = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoExpandReasoning, enabled);
  }

  Future<void> setMessagePageSize(int size) async {
    _messagePageSize = size.clamp(10, 100);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kMessagePageSize, _messagePageSize);
  }

  Future<void> setDefaultAgentId(String agentId) async {
    _defaultAgentId = agentId;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDefaultAgentId, agentId);
  }

  Future<void> setVoiceLanguage(String lang) async {
    _voiceLanguage = lang;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kVoiceLanguage, lang);
  }

  Future<void> toggleWorkspaceCollapsed(String key) async {
    if (_collapsedWorkspaces.contains(key)) {
      _collapsedWorkspaces = {..._collapsedWorkspaces}..remove(key);
    } else {
      _collapsedWorkspaces = {..._collapsedWorkspaces, key};
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kCollapsedWorkspaces, _collapsedWorkspaces.toList());
  }

  Future<void> setWorkspacesCollapsed(Iterable<String> keys, bool collapsed) async {
    final next = {..._collapsedWorkspaces};
    if (collapsed) {
      next.addAll(keys);
    } else {
      next.removeAll(keys);
    }
    _collapsedWorkspaces = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kCollapsedWorkspaces, _collapsedWorkspaces.toList());
  }

  Future<void> setSidebarSortMode(String mode) async {
    final normalized = mode == 'recent' ? 'recent' : 'project';
    if (_sidebarSortMode == normalized) return;
    _sidebarSortMode = normalized;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSidebarSortMode, normalized);
  }

  void setInputDraft(String key, String text) {
    if (key.isEmpty) return;
    final prev = _inputDrafts[key] ?? '';
    if (prev == text) return;
    if (text.isEmpty) {
      _inputDrafts.remove(key);
    } else {
      _inputDrafts.remove(key);
      _inputDrafts[key] = text;
      while (_inputDrafts.length > _maxStoredDrafts) {
        _inputDrafts.remove(_inputDrafts.keys.first);
      }
    }
    _draftsDirty = true;
    _draftPersistTimer?.cancel();
    _draftPersistTimer = Timer(const Duration(milliseconds: 250), () {
      flushInputDrafts();
    });
  }

  Future<void> removeInputDraft(String key) async {
    if (key.isEmpty) return;
    final removed = _inputDrafts.remove(key) != null;
    if (removed || _draftsDirty) {
      _draftsDirty = true;
      await flushInputDrafts();
    }
  }

  Future<void> flushInputDrafts() async {
    _draftPersistTimer?.cancel();
    _draftPersistTimer = null;
    if (!_draftsDirty) return;
    _draftsDirty = false;
    final encoded = jsonEncode(_inputDrafts);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kInputDrafts, encoded);
    } catch (_) {
      _draftsDirty = true;
    }
  }

  @override
  void dispose() {
    _draftPersistTimer?.cancel();
    _draftPersistTimer = null;
    if (_draftsDirty) {
      flushInputDrafts();
    }
    super.dispose();
  }

  Future<void> _applyKeepScreenOn(bool enabled) async {
    try {
      await _deviceChannel.invokeMethod('setKeepScreenOn', {'enabled': enabled});
    } catch (_) {
      // Safe no-op in unit tests / non-Android platforms
    }
  }
}
