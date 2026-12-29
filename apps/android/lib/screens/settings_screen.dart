import 'package:flutter/material.dart';
import '../models/bridge_models.dart';
import '../services/app_settings.dart';
import '../services/app_updater.dart';
import '../services/bridge_controller.dart';
import 'connect_screen.dart';
import 'agent_connection_tile.dart';
import 'tunnel_settings_screen.dart';
import 'voice_asr_settings_screen.dart';

class SettingsScreen extends StatelessWidget {
  final BridgeController controller;
  final AppSettings settings;

  const SettingsScreen({
    super.key,
    required this.controller,
    required this.settings,
  });

  String _themeLabel(ThemeMode mode) {
    return switch (mode) {
      ThemeMode.system => '跟随系统',
      ThemeMode.light => '浅色模式',
      ThemeMode.dark => '深色模式',
    };
  }

  String _agentLabel(String id) {
    if (id.isEmpty) return '自动（优先最近连接）';
    for (final a in controller.agents) {
      if (a.id == id) return a.displayName;
    }
    return switch (id) {
      'deepseek-harness' => 'DeepSeek Harness',
      'codex' => 'Codex (GPT)',
      'dot' => 'Dot',
      'antigravity' => 'Antigravity (反重力)',
      'antigravity-cli' => 'Antigravity CLI',
      'claude-code' => 'Claude Code',
      'opencode' => 'OpenCode',
      'cursor' => 'Cursor CLI',
      'pi' => 'Pi',
      _ => id,
    };
  }

  Future<void> _pickTheme(BuildContext context) async {
    final picked = await showModalBottomSheet<ThemeMode>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final mode in [ThemeMode.system, ThemeMode.light, ThemeMode.dark])
              ListTile(
                title: Text(_themeLabel(mode)),
                trailing: settings.themeMode == mode
                    ? Icon(Icons.check_rounded, color: Theme.of(ctx).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, mode),
              ),
          ],
        ),
      ),
    );
    if (picked != null) {
      await settings.setThemeMode(picked);
    }
  }

  Future<void> _pickPageSize(BuildContext context) async {
    final options = <(int, String)>[
      (10, '极速加载 · 极省流量'),
      (15, '更省流量 · 长会话更快'),
      (25, '推荐 · 平衡流畅度与上下文'),
      (50, '一次查看更多历史消息'),
      (100, '单次最大条数'),
    ];
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '分页消息条数',
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '当前设置：每次加载 ${settings.messagePageSize} 条消息',
                      style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              for (final opt in options)
                ListTile(
                  leading: Container(
                    width: 44,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: (settings.messagePageSize == opt.$1
                              ? scheme.primary
                              : scheme.surfaceContainerHighest)
                          .withValues(alpha: settings.messagePageSize == opt.$1 ? 0.18 : 0.8),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${opt.$1}条',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: settings.messagePageSize == opt.$1
                            ? scheme.primary
                            : scheme.onSurface,
                      ),
                    ),
                  ),
                  title: Text('每次加载 ${opt.$1} 条消息'),
                  subtitle: Text(opt.$2, style: const TextStyle(fontSize: 12)),
                  trailing: settings.messagePageSize == opt.$1
                      ? Icon(Icons.check_rounded, color: scheme.primary)
                      : null,
                  onTap: () => Navigator.pop(ctx, opt.$1),
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    if (picked != null) {
      await settings.setMessagePageSize(picked);
    }
  }

  String _voiceLangLabel(String lang) {
    return switch (lang) {
      'zh' => '中文（含英文词）',
      'en' => 'English',
      'ja' => '日本語',
      _ => '自动（中 / 英 / 日混合）',
    };
  }

  Future<void> _pickVoiceLanguage(BuildContext context) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final lang in ['auto', 'zh', 'en', 'ja'])
              ListTile(
                title: Text(_voiceLangLabel(lang)),
                trailing: settings.voiceLanguage == lang
                    ? Icon(Icons.check_rounded, color: Theme.of(ctx).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, lang),
              ),
          ],
        ),
      ),
    );
    if (picked != null) {
      await settings.setVoiceLanguage(picked);
    }
  }

  Future<void> _pickDefaultAgent(BuildContext context) async {
    final ids = <String>[
      '',
      ...controller.agents.map((a) => a.id),
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final id in ids)
              ListTile(
                title: Text(_agentLabel(id)),
                trailing: settings.defaultAgentId == id
                    ? Icon(Icons.check_rounded, color: Theme.of(ctx).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, id),
              ),
          ],
        ),
      ),
    );
    if (picked != null) {
      await settings.setDefaultAgentId(picked);
    }
  }

  Future<void> _addNewHost(BuildContext context) async {
    final mode = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.qr_code_scanner_rounded),
              title: const Text('扫描新主机二维码'),
              subtitle: const Text('在要连接的电脑上打开配对页', style: TextStyle(fontSize: 12)),
              onTap: () => Navigator.pop(ctx, 'qr'),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste_rounded),
              title: const Text('粘贴新主机配对串'),
              subtitle: const Text('通过远程工具复制 agentbridge://pair?d=... 后粘贴', style: TextStyle(fontSize: 12)),
              onTap: () => Navigator.pop(ctx, 'manual'),
            ),
          ],
        ),
      ),
    );
    if (mode == null || !context.mounted) return;

    String? rawPair;
    if (mode == 'qr') {
      rawPair = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => const QrScannerPage()),
      );
    } else if (mode == 'manual') {
      final ctrl = TextEditingController();
      rawPair = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('添加新主机'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: '粘贴配对串...',
              hintMaxLines: 1,
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('配对'),
            ),
          ],
        ),
      );
      ctrl.dispose();
    }

    if (rawPair == null || rawPair.isEmpty || !context.mounted) return;
    try {
      await controller.pairWithQrString(rawPair);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已添加并连接到 ${controller.hostConfig?.hostName ?? "新主机"}')),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('配对失败: $e')),
        );
      }
    }
  }

  Future<void> _confirmRemoveHost(BuildContext context, PairedHostConfig host) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除主机'),
        content: Text('确定移除“${host.hostName}”吗？移除后下次需重新配对。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await controller.removeSavedHost(host.id);
    }
  }

  void _showAboutDetail(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('关于 AgentBridge'),
        content: const Text(
          '版本：v1.0\n'
          '协议：AgentBridge Protocol v1\n'
          '架构：Rust Hub 守护服务 + Flutter 移动端\n'
          '支持 Agent：DeepSeek Harness · Codex (GPT) · Antigravity (反重力)\n'
          '多端能力：支持保存多台电脑主机一键切换，单台主机支持多台手机/终端同时连接实时同步。',
          style: TextStyle(height: 1.55, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  Widget _agentSettingsPage(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([controller, settings]),
      builder: (context, _) {
        final currentHost = controller.hostConfig;
        final connected = controller.status == ConnectionStatus.connected;
        return Scaffold(
          appBar: AppBar(title: const Text('Agent 选择')),
          body: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              ListTile(
                leading: const Icon(Icons.smart_toy_outlined),
                title: const Text('默认 Agent'),
                subtitle: Text(_agentLabel(settings.defaultAgentId)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pickDefaultAgent(context),
              ),
              if (currentHost != null && controller.hostAgents.isNotEmpty) ...[
                const Divider(height: 24),
                _SectionHeader(title: 'Agent 连接 · ${currentHost.hostName}'),
                if (controller.client.hubVersion case final String version)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text('Windows Hub · $version'),
                  )
                else if (controller.hostAgents.every((a) => a.connectionMode == null))
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text('电脑使用旧版 Hub，仍可聊天。更新电脑后可按软件选择连接方式。'),
                  ),
                if (controller.hostAgents.any((a) => a.connectionMode != null))
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text('只影响当前电脑，所有配对手机同步生效。关闭连接会保留原有对话。'),
                  ),
                for (final ha in controller.hostAgents.where((a) => a.connectionMode != null))
                  AgentConnectionTile(
                    key: ValueKey('${currentHost.id}:${ha.id}'),
                    agent: ha,
                    enabled: connected,
                    onChange: (mode) => controller.setAgentConnection(currentHost.id, ha, mode),
                    onLaunch: () => controller.launchHostAgent(ha.id),
                  ),
                for (final ha in controller.hostAgents.where((a) => a.installed && a.connectionMode == null))
                  ListTile(
                    leading: Icon(
                      Icons.circle,
                      size: 12,
                      color: ha.connected ? Colors.green : Colors.orange,
                    ),
                    title: Text(ha.displayName),
                    subtitle: Text(
                      ha.connected
                          ? (ha.processRunning ? '桌面端运行中 · 已在线' : '后台协议已在线')
                          : (ha.processRunning ? '桌面端启动中...' : '未启动 · 点击右侧远程启动'),
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: controller.isLaunchingAgent(ha.id)
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : (!ha.connected && ha.launchable)
                            ? FilledButton.tonal(
                                onPressed: () async {
                                  try {
                                    final msg = await controller.launchHostAgent(ha.id);
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(content: Text(msg)),
                                      );
                                    }
                                  } catch (e) {
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(content: Text('启动失败: $e')),
                                      );
                                    }
                                  }
                                },
                                child: const Text('启动'),
                              )
                            : Text(
                                '在线',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.green.shade400,
                                ),
                              ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Listenable.merge([controller, settings]),
      builder: (context, _) {
        final currentHost = controller.hostConfig;
        final connected = controller.status == ConnectionStatus.connected;
        final savedHosts = controller.savedHosts;

        return Scaffold(
          appBar: AppBar(
            title: const Text('设置'),
          ),
          body: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              _SectionHeader(title: '主机管理（支持多台电脑）'),
              for (final host in savedHosts)
                ListTile(
                  leading: Icon(
                    Icons.computer_rounded,
                    color: host.id == currentHost?.id
                        ? (connected ? Colors.green : Colors.orange)
                        : scheme.onSurfaceVariant,
                  ),
                  title: Text(
                    host.hostName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    host.activeEndpoint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: host.id == currentHost?.id
                      ? Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: (connected ? Colors.green : Colors.orange).withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            connected ? '当前在线' : '重连中',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: connected ? Colors.green.shade400 : Colors.orange.shade400,
                            ),
                          ),
                        )
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FilledButton.tonal(
                              onPressed: () => controller.connectToSavedHost(host),
                              child: const Text('切换'),
                            ),
                            IconButton(
                              tooltip: '移除主机',
                              icon: const Icon(Icons.delete_outline_rounded, size: 19),
                              onPressed: () => _confirmRemoveHost(context, host),
                            ),
                          ],
                        ),
                ),
              ListTile(
                leading: Icon(Icons.add_circle_outline_rounded, color: scheme.primary),
                title: const Text('添加新主机'),
                subtitle: const Text('扫描二维码或粘贴配对串，连接另一台电脑', style: TextStyle(fontSize: 12)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _addNewHost(context),
              ),
              if (currentHost != null)
                ListTile(
                  leading: const Icon(Icons.alt_route_rounded),
                  title: const Text('远程穿透线路'),
                  subtitle: Text(
                    controller.hostTunnel != null
                        ? '当前：${controller.hostTunnel!.currentProviderName}'
                        : '自定义 Serveo、Pinggy、Cloudflare、ngrok、VPS 或纯直连',
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => TunnelSettingsScreen(controller: controller),
                      ),
                    );
                  },
                ),
              SwitchListTile(
                secondary: const Icon(Icons.bolt_rounded),
                title: const Text('公网消息直连'),
                subtitle: Text(
                  controller.client.direct?.ready == true
                      ? 'WebRTC 已验证 · 本次直连回执 ${controller.client.direct!.delivered} 条'
                      : controller.allowDirect
                          ? '公网连接后自动尝试，未就绪时沿用当前线路。对端和 STUN 服务可见网络地址。'
                          : '已关闭，消息沿用当前线路',
                  style: const TextStyle(fontSize: 12),
                ),
                value: controller.allowDirect,
                onChanged: controller.setAllowDirect,
              ),
              ListTile(
                leading: const Icon(Icons.sync_rounded),
                title: const Text('立即刷新同步'),
                subtitle: const Text('拉取当前主机所有 Agent、项目与对话', style: TextStyle(fontSize: 12)),
                onTap: () async {
                  try {
                    await controller.refreshSnapshot();
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('已同步最新项目与对话')),
                      );
                    }
                  } catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('刷新失败: $e')),
                      );
                    }
                  }
                },
              ),
              const Divider(height: 24),
              ListTile(
                leading: const Icon(Icons.smart_toy_outlined),
                title: const Text('Agent 选择'),
                subtitle: Text('默认 · ${_agentLabel(settings.defaultAgentId)}'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: _agentSettingsPage),
                ),
              ),
              const Divider(height: 24),
              _SectionHeader(title: '对话通知'),
              ListTile(
                leading: const Icon(Icons.notifications_outlined),
                title: Text(settings.alertsAllowed ? '对话提醒已开启' : '开启对话提醒'),
                subtitle: Text(settings.alertsAllowed
                    ? '完成、提问、审批或中断时提醒，点通知查看对话'
                    : '请在系统设置中允许通知和横幅提醒'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: settings.openAlertSettings,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.sync_rounded),
                title: const Text('后台持续连接'),
                subtitle: const Text('切到后台后继续监听当前电脑，会显示常驻通知并增加耗电'),
                value: settings.backgroundConnection,
                onChanged: settings.alertsAllowed || settings.backgroundConnection
                    ? settings.setBackgroundConnection : null,
              ),
              const Divider(height: 24),
              _SectionHeader(title: '外观与偏好'),
              ListTile(
                leading: const Icon(Icons.brightness_6_outlined),
                title: const Text('主题外观'),
                subtitle: Text(_themeLabel(settings.themeMode)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pickTheme(context),
              ),
              ListTile(
                leading: const Icon(Icons.format_list_numbered_rounded),
                title: const Text('分页消息条数'),
                subtitle: Text('每次加载 ${settings.messagePageSize} 条'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pickPageSize(context),
              ),
              ListTile(
                leading: const Icon(Icons.mic_none_rounded),
                title: const Text('语音识别语言'),
                subtitle: Text(_voiceLangLabel(settings.voiceLanguage)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pickVoiceLanguage(context),
              ),
              if (currentHost != null)
                ListTile(
                  leading: const Icon(Icons.graphic_eq_rounded),
                  title: const Text('语音识别服务'),
                  subtitle: Text(
                    controller.hostVoiceAsr != null
                        ? '当前：${controller.hostVoiceAsr!.currentProviderName}'
                        : '免费云端（硅基流动 / Groq）、本地离线或自定义 ASR',
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => VoiceAsrSettingsScreen(controller: controller),
                      ),
                    );
                  },
                ),
              SwitchListTile(
                secondary: const Icon(Icons.psychology_outlined),
                title: const Text('默认展开思考过程'),
                value: settings.autoExpandReasoning,
                onChanged: (v) => settings.setAutoExpandReasoning(v),
              ),
              const Divider(height: 24),
              ListTile(
                leading: Icon(Icons.system_update_rounded, color: scheme.primary),
                title: const Text('检查应用更新'),
                subtitle: const Text('检测 GitHub Release 新版本并自动下载安装', style: TextStyle(fontSize: 12)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => AppUpdater.checkAndPromptIfAvailable(context, manual: true),
              ),
              ListTile(
                leading: Icon(Icons.info_outline_rounded, color: scheme.primary),
                title: const Text('关于'),
                subtitle: const Text('AgentBridge v1.0'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _showAboutDetail(context),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}
