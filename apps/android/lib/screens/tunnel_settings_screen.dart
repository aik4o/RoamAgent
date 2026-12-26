import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/bridge_models.dart';
import '../services/bridge_controller.dart';

class TunnelSettingsScreen extends StatefulWidget {
  final BridgeController controller;

  const TunnelSettingsScreen({super.key, required this.controller});

  @override
  State<TunnelSettingsScreen> createState() => _TunnelSettingsScreenState();
}

class _TunnelSettingsScreenState extends State<TunnelSettingsScreen> {
  HostTunnelInfo? _info;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _info = widget.controller.hostTunnel;
    _load();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final info = await widget.controller.fetchHostTunnel();
      if (!mounted) return;
      setState(() {
        _info = info;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  String _providerDisplayName(String id) {
    final providers = _info?.providers ?? const <TunnelProviderInfo>[];
    for (final p in providers) {
      if (p.id == id) return p.name;
    }
    return id;
  }

  (String, Color) _statusBadge(TunnelRuntimeStatus st) {
    return switch (st.state) {
      'connected' => ('已连接', Colors.green),
      'disabled' => ('仅直连', Colors.blue),
      'error' => ('异常', Colors.redAccent),
      _ => ('连接中', Colors.orange),
    };
  }

  Future<void> _openProviderConfig(TunnelProviderInfo provider) async {
    final current = _info?.config ?? const TunnelConfig();
    final fields = provider.fields;

    final subCtrl = TextEditingController(text: current.customSubdomain);
    final tokenCtrl = TextEditingController(
      text: current.provider == provider.id ? current.token : '',
    );
    final domainCtrl = TextEditingController(
      text: current.provider == provider.id ? current.customDomain : '',
    );
    final pubUrlCtrl = TextEditingController(
      text: current.provider == provider.id ? current.publicUrl : '',
    );
    final sshHostCtrl = TextEditingController(
      text: current.provider == provider.id
          ? current.sshHost
          : (provider.id == 'bore' ? 'bore.pub' : ''),
    );
    final sshPortCtrl = TextEditingController(text: current.sshPort.toString());
    final remotePortCtrl = TextEditingController(text: current.remotePort.toString());

    final nextCfg = await showModalBottomSheet<TunnelConfig>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
        final scheme = Theme.of(ctx).colorScheme;
        return Padding(
          padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      provider.name,
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        provider.badge,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: scheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(provider.summary, style: const TextStyle(fontSize: 13, height: 1.45)),
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '要求：${provider.requirements}',
                    style: TextStyle(fontSize: 12, height: 1.45, color: scheme.onSurfaceVariant),
                  ),
                ),
                if (!provider.available) ...[
                  const SizedBox(height: 8),
                  Text(
                    '提示：当前未在电脑端检测到该线路所需的本地组件，切换后可能无法建立连接。',
                    style: TextStyle(fontSize: 12, color: scheme.error),
                  ),
                ],
                if (fields.contains('customSubdomain')) ...[
                  const SizedBox(height: 14),
                  TextField(
                    controller: subCtrl,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '自定义子域名（可选）',
                      hintText: '留空随机分配，如 my-pc',
                    ),
                  ),
                ],
                if (fields.contains('token')) ...[
                  const SizedBox(height: 14),
                  TextField(
                    controller: tokenCtrl,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: switch (provider.id) {
                        'cloudflare_token' => 'Cloudflare Tunnel Token（必填）',
                        'ngrok' => 'ngrok Authtoken（已配置过可留空）',
                        'bore' => '自建 bore Secret（公共 bore.pub 留空）',
                        _ => 'Pinggy Token（免费版留空）',
                      },
                      hintText: provider.id == 'cloudflare_token'
                          ? '从 CF Zero Trust 后台复制 eyJ...'
                          : '留空则使用默认免费档',
                    ),
                  ),
                ],
                if (fields.contains('customDomain')) ...[
                  const SizedBox(height: 14),
                  TextField(
                    controller: domainCtrl,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '固定域名（可选）',
                      hintText: '如 https://xxx.ngrok-free.app',
                    ),
                  ),
                ],
                if (fields.contains('sshHost')) ...[
                  const SizedBox(height: 14),
                  TextField(
                    controller: sshHostCtrl,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: provider.id == 'bore' ? 'bore 服务器地址' : 'VPS SSH 地址（必填）',
                      hintText: provider.id == 'bore' ? 'bore.pub' : '如 root@vps.example.com',
                    ),
                  ),
                ],
                if (fields.contains('sshPort') || fields.contains('remotePort')) ...[
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      if (fields.contains('sshPort'))
                        Expanded(
                          child: TextField(
                            controller: sshPortCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              border: OutlineInputBorder(),
                              labelText: 'SSH 端口',
                              hintText: '22',
                            ),
                          ),
                        ),
                      if (fields.contains('sshPort') && fields.contains('remotePort'))
                        const SizedBox(width: 12),
                      if (fields.contains('remotePort'))
                        Expanded(
                          child: TextField(
                            controller: remotePortCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              border: OutlineInputBorder(),
                              labelText: 'VPS 远程端口',
                              hintText: '19528',
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                if (fields.contains('publicUrl')) ...[
                  const SizedBox(height: 14),
                  TextField(
                    controller: pubUrlCtrl,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '公网访问地址（必填）',
                      hintText: '如 https://bridge.example.com',
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        onPressed: () {
                          final cfg = TunnelConfig(
                            provider: provider.id,
                            customSubdomain: fields.contains('customSubdomain')
                                ? subCtrl.text.trim()
                                : current.customSubdomain,
                            token: fields.contains('token') ? tokenCtrl.text.trim() : '',
                            customDomain:
                                fields.contains('customDomain') ? domainCtrl.text.trim() : '',
                            publicUrl: fields.contains('publicUrl') ? pubUrlCtrl.text.trim() : '',
                            sshHost: fields.contains('sshHost') ? sshHostCtrl.text.trim() : '',
                            sshPort: int.tryParse(sshPortCtrl.text.trim()) ?? 22,
                            remotePort: int.tryParse(remotePortCtrl.text.trim()) ?? 19528,
                          );
                          Navigator.pop(ctx, cfg);
                        },
                        child: const Text('保存并切换'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    subCtrl.dispose();
    tokenCtrl.dispose();
    domainCtrl.dispose();
    pubUrlCtrl.dispose();
    sshHostCtrl.dispose();
    sshPortCtrl.dispose();
    remotePortCtrl.dispose();

    if (nextCfg == null || !mounted) return;
    await _applyConfig(nextCfg);
  }

  Future<void> _applyConfig(TunnelConfig nextCfg) async {
    setState(() => _saving = true);
    try {
      final updated = await widget.controller.updateHostTunnel(nextCfg);
      if (!mounted) return;
      setState(() {
        _info = updated;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已切换到「${_providerDisplayName(nextCfg.provider)}」，正在建立新线路...')),
      );
      // Poll once after a short delay so user sees the newly assigned URL / connected status
      await Future<void>.delayed(const Duration(seconds: 3));
      if (mounted) {
        await _load(silent: true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('切换失败: $e')),
      );
    }
  }

  Widget _buildStatusCard(BuildContext context, HostTunnelInfo info) {
    final scheme = Theme.of(context).colorScheme;
    final (statusText, statusColor) = _statusBadge(info.status);
    final selectedName = _providerDisplayName(info.config.provider);
    final activeText = info.config.provider == 'auto' && info.status.activeProvider != 'auto'
        ? '$selectedName → ${_providerDisplayName(info.status.activeProvider)}'
        : selectedName;

    return Card(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      elevation: 0,
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.shield_outlined, size: 18, color: scheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    activeText,
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    statusText,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '所有公网线路仅转发到 E2EE v2 专用隔离端口 127.0.0.1:${info.tunnelPort}，中转服务商无法查看或解密任何对话内容。',
              style: TextStyle(fontSize: 12, height: 1.45, color: scheme.onSurfaceVariant),
            ),
            if (info.status.currentUrl != null && info.status.currentUrl!.isNotEmpty) ...[
              const SizedBox(height: 8),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: info.status.currentUrl!));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制当前公网地址')),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      Icon(Icons.link_rounded, size: 15, color: scheme.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          info.status.currentUrl!,
                          style: TextStyle(fontSize: 12, color: scheme.primary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.copy_rounded, size: 14),
                    ],
                  ),
                ),
              ),
            ],
            if (info.status.lastError != null && info.status.lastError!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '最近提示：${info.status.lastError}',
                style: TextStyle(fontSize: 12, color: scheme.error),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final entry in [
                  ('SSH', info.environment['ssh'] == true),
                  ('cloudflared', info.environment['cloudflared'] == true),
                  ('ngrok', info.environment['ngrok'] == true),
                  ('bore', info.environment['bore'] == true),
                  ('Tailscale', info.environment['tailscale'] == true),
                ])
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: (entry.$2 ? Colors.green : scheme.onSurfaceVariant)
                          .withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${entry.$1} ${entry.$2 ? "✓" : "未安装"}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: entry.$2 ? Colors.green.shade400 : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProviderTile(BuildContext context, TunnelProviderInfo p, bool selected) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Icon(
        selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
      ),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            p.name,
            style: TextStyle(
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              fontSize: 14,
            ),
          ),
          const SizedBox(height: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: (selected ? scheme.primary : scheme.secondaryContainer)
                  .withValues(alpha: selected ? 0.16 : 0.8),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              p.badge,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: selected ? scheme.primary : scheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              p.summary,
              style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 2),
            Text(
              p.requirements,
              style: TextStyle(
                fontSize: 11.5,
                color: p.available
                    ? scheme.onSurfaceVariant.withValues(alpha: 0.85)
                    : scheme.error.withValues(alpha: 0.85),
              ),
            ),
          ],
        ),
      ),
      trailing: const Icon(Icons.chevron_right_rounded, size: 18),
      onTap: _saving ? null : () => _openProviderConfig(p),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final info = _info;

    final groups = <(String, List<String>)>[
      ('智能自动', ['auto']),
      ('免费免注册（开箱即用）', ['serveo_443', 'pinggy_443', 'serveo_22', 'localhost_run']),
      ('免费（需安装组件或免费账号）', ['cloudflare_quick', 'cloudflare_token', 'ngrok', 'bore']),
      ('自建与零中转（高隐私）', ['custom_ssh', 'custom_url', 'direct_only']),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('远程穿透线路'),
        actions: [
          if (_saving)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            IconButton(
              tooltip: '刷新状态',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: () => _load(),
            ),
        ],
      ),
      body: _loading && info == null
          ? const Center(child: CircularProgressIndicator())
          : info == null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.cloud_off_rounded, size: 40, color: scheme.error),
                        const SizedBox(height: 12),
                        Text(_error ?? '无法读取电脑端线路设置', textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton(onPressed: () => _load(), child: const Text('重试')),
                      ],
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    _buildStatusCard(context, info),
                    for (final group in groups) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                        child: Text(
                          group.$1,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                      ),
                      for (final id in group.$2)
                        for (final p in info.providers.where((item) => item.id == id))
                          _buildProviderTile(context, p, info.config.provider == p.id),
                    ],
                  ],
                ),
    );
  }
}
