import 'package:flutter/material.dart';
import '../models/bridge_models.dart';
import '../services/bridge_controller.dart';

class VoiceAsrSettingsScreen extends StatefulWidget {
  final BridgeController controller;

  const VoiceAsrSettingsScreen({super.key, required this.controller});

  @override
  State<VoiceAsrSettingsScreen> createState() => _VoiceAsrSettingsScreenState();
}

class _VoiceAsrSettingsScreenState extends State<VoiceAsrSettingsScreen> {
  HostVoiceAsrInfo? _info;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _info = widget.controller.hostVoiceAsr;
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
      final info = await widget.controller.fetchHostVoiceAsr();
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

  Future<void> _openProviderSheet(VoiceAsrProviderInfo provider) async {
    final current = _info?.config ?? const VoiceAsrConfig();
    final sameFamily = current.provider == provider.id ||
        (current.provider.startsWith('siliconflow_') && provider.id.startsWith('siliconflow_')) ||
        (current.provider.startsWith('groq_') && provider.id.startsWith('groq_'));

    final baseUrlCtrl = TextEditingController(
      text: current.provider == provider.id && current.baseUrl.isNotEmpty
          ? current.baseUrl
          : provider.defaultBaseUrl,
    );
    final modelCtrl = TextEditingController(
      text: current.provider == provider.id && current.model.isNotEmpty
          ? current.model
          : provider.defaultModel,
    );
    final keyCtrl = TextEditingController();

    final nextCfg = await showModalBottomSheet<VoiceAsrConfig>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
        final scheme = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
            child: Column(
              mainAxisSize: MainAxisSize.min,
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
                const SizedBox(height: 10),
                Text(provider.summary, style: const TextStyle(fontSize: 13, height: 1.45)),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '说明：${provider.requirements}',
                    style: TextStyle(fontSize: 12, height: 1.45, color: scheme.onSurfaceVariant),
                  ),
                ),
                if (!provider.available) ...[
                  const SizedBox(height: 8),
                  Text(
                    '提示：电脑端尚未检测到该离线模型文件，建议优先选用上方的免费云端语音服务。',
                    style: TextStyle(fontSize: 12, color: scheme.error),
                  ),
                ],
                if (provider.editableEndpoint) ...[
                  const SizedBox(height: 14),
                  TextField(
                    controller: baseUrlCtrl,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '接口地址（Base URL 或 /audio/transcriptions）',
                      hintText: '如 https://api.example.com/v1',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: modelCtrl,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '模型名称',
                      hintText: '如 whisper-1 或 FunAudioLLM/SenseVoiceSmall',
                    ),
                  ),
                ],
                if (provider.requiresApiKey || provider.editableEndpoint) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: keyCtrl,
                    obscureText: true,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: provider.requiresApiKey ? 'API Key（必填）' : 'API Key（可选）',
                      hintText: sameFamily && current.apiKeySet
                          ? '已保存 (${current.apiKeyHint})，留空保持不变'
                          : '输入服务商 API Key',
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
                          final cfg = VoiceAsrConfig(
                            provider: provider.id,
                            baseUrl: provider.editableEndpoint
                                ? baseUrlCtrl.text.trim()
                                : provider.defaultBaseUrl,
                            model: provider.editableEndpoint
                                ? modelCtrl.text.trim()
                                : provider.defaultModel,
                            apiKey: keyCtrl.text.trim(),
                          );
                          Navigator.pop(ctx, cfg);
                        },
                        child: const Text('保存并启用'),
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

    baseUrlCtrl.dispose();
    modelCtrl.dispose();
    keyCtrl.dispose();

    if (nextCfg == null || !mounted) return;
    setState(() => _saving = true);
    try {
      final updated = await widget.controller.updateHostVoiceAsr(nextCfg);
      if (!mounted) return;
      setState(() {
        _info = updated;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('语音识别已切换为「${updated.currentProviderName}」')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败: $e')),
      );
    }
  }

  Widget _buildStatusCard(BuildContext context, HostVoiceAsrInfo info) {
    final scheme = Theme.of(context).colorScheme;
    final isLocal = info.config.provider == 'local_sensevoice';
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
                Icon(
                  isLocal ? Icons.computer_rounded : Icons.cloud_done_outlined,
                  size: 18,
                  color: scheme.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    info.currentProviderName,
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    isLocal ? '本地离线运行' : '成熟云端 ASR',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Colors.green.shade400,
                    ),
                  ),
                ),
                if (!isLocal && info.config.apiKeySet)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      'Key: ${info.config.apiKeyHint}',
                      style: TextStyle(fontSize: 11, color: scheme.primary),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '停录后整段提交识别，不实时覆盖输入框编辑内容；不保存语音文本日志，也不经过外部 LLM 二次改写。',
              style: TextStyle(fontSize: 12, height: 1.45, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProviderTile(BuildContext context, VoiceAsrProviderInfo p, bool selected) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      leading: Icon(
        selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
      ),
      title: Text(
        p.name,
        style: TextStyle(
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          fontSize: 14,
        ),
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: (selected ? scheme.primary : scheme.secondaryContainer)
                        .withValues(alpha: selected ? 0.16 : 0.85),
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
                if (!p.available)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.error.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '未检测到本地模型',
                      style: TextStyle(fontSize: 10.5, color: scheme.error),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              p.summary,
              style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 2),
            Text(
              p.requirements,
              style: TextStyle(
                fontSize: 11.5,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
              ),
            ),
          ],
        ),
      ),
      trailing: const Icon(Icons.chevron_right_rounded, size: 18),
      onTap: _saving ? null : () => _openProviderSheet(p),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final info = _info;

    final groups = <(String, List<String>)>[
      (
        '免费云端服务商（推荐 · 高准确率）',
        ['siliconflow_sensevoice', 'siliconflow_telespeech', 'groq_whisper_turbo', 'groq_whisper_v3']
      ),
      ('免费本地离线', ['local_sensevoice']),
      ('自定义接口', ['custom_openai']),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('语音识别服务'),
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
                        Icon(Icons.mic_off_rounded, size: 40, color: scheme.error),
                        const SizedBox(height: 12),
                        Text(_error ?? '无法读取主机语音识别配置', textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton(onPressed: () => _load(), child: const Text('重试')),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => _load(silent: true),
                  child: ListView(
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
                ),
    );
  }
}
