import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppSettings extends ChangeNotifier {
  static const _kThemeMode = 'ab_setting_theme_mode';
  static const _kKeepScreenOn = 'ab_setting_keep_screen_on';
  static const _kAutoExpandReasoning = 'ab_setting_auto_expand_reasoning';
  static const _kMessagePageSize = 'ab_setting_message_page_size';
  static const _kDefaultAgentId = 'ab_setting_default_agent_id';
  static const _kVoiceLanguage = 'ab_setting_voice_language';
  static const _kCollapsedWorkspaces = 'ab_setting_collapsed_workspaces';
  static const _kSidebarSortMode = 'ab_setting_sidebar_sort_mode';

  static const _deviceChannel = MethodChannel('agent_bridge/device');

  ThemeMode _themeMode = ThemeMode.system;
  ThemeMode get themeMode => _themeMode;

  bool _keepScreenOn = false;
  bool get keepScreenOn => _keepScreenOn;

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

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final themeStr = prefs.getString(_kThemeMode) ?? 'system';
    _themeMode = switch (themeStr) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    _keepScreenOn = prefs.getBool(_kKeepScreenOn) ?? false;
    _autoExpandReasoning = prefs.getBool(_kAutoExpandReasoning) ?? false;
    _messagePageSize = (prefs.getInt(_kMessagePageSize) ?? 25).clamp(10, 100);
    _defaultAgentId = prefs.getString(_kDefaultAgentId) ?? '';
    _voiceLanguage = prefs.getString(_kVoiceLanguage) ?? 'auto';
    _collapsedWorkspaces = (prefs.getStringList(_kCollapsedWorkspaces) ?? const <String>[]).toSet();
    final sortRaw = prefs.getString(_kSidebarSortMode) ?? 'project';
    _sidebarSortMode = sortRaw == 'recent' ? 'recent' : 'project';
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

  Future<void> _applyKeepScreenOn(bool enabled) async {
    try {
      await _deviceChannel.invokeMethod('setKeepScreenOn', {'enabled': enabled});
    } catch (_) {
      // Safe no-op in unit tests / non-Android platforms
    }
  }
}
