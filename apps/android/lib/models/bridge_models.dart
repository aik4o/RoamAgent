import 'dart:convert';
import 'chat_file.dart';

class QrPairingPayload {
  final int version;
  final String hostName;
  final List<String> endpoints;
  final String pairToken;

  const QrPairingPayload({
    required this.version,
    required this.hostName,
    required this.endpoints,
    required this.pairToken,
  });

  factory QrPairingPayload.fromJson(Map<String, dynamic> json) {
    final endpointsRaw = json['endpoints'];
    final endpoints = endpointsRaw is List
        ? endpointsRaw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    return QrPairingPayload(
      version: (json['v'] as num?)?.toInt() ?? 1,
      hostName: (json['hostName'] ?? 'PC').toString(),
      endpoints: endpoints,
      pairToken: (json['pairToken'] ?? '').toString(),
    );
  }

  /// Parse `agentbridge://pair?d=<base64url>` or raw JSON payload.
  static QrPairingPayload parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('agentbridge://')) {
      final uri = Uri.parse(trimmed);
      final encoded = uri.queryParameters['d'];
      if (encoded == null || encoded.isEmpty) {
        throw const FormatException('二维码中缺少配对参数');
      }
      final normalized = base64Url.normalize(encoded);
      final jsonStr = utf8.decode(base64Url.decode(normalized));
      final map = jsonDecode(jsonStr);
      if (map is! Map<String, dynamic>) {
        throw const FormatException('二维码格式无效');
      }
      final parsed = QrPairingPayload.fromJson(map);
      if (parsed.endpoints.isEmpty || parsed.pairToken.isEmpty) {
        throw const FormatException('二维码缺少主机地址或令牌');
      }
      return parsed;
    }
    final map = jsonDecode(trimmed);
    if (map is! Map<String, dynamic>) {
      throw const FormatException('无法识别的配对内容');
    }
    final parsed = QrPairingPayload.fromJson(map);
    if (parsed.endpoints.isEmpty || parsed.pairToken.isEmpty) {
      throw const FormatException('配对内容不完整');
    }
    return parsed;
  }
}

class PairedHostConfig {
  final String id;
  final String hostName;
  final String activeEndpoint;
  final List<String> endpoints;
  final String token;
  final String relaySecret;
  final int lastConnectedAt;

  const PairedHostConfig({
    required this.id,
    required this.hostName,
    required this.activeEndpoint,
    required this.endpoints,
    required this.token,
    this.relaySecret = '',
    this.lastConnectedAt = 0,
  });

  PairedHostConfig copyWith({
    String? hostName,
    String? activeEndpoint,
    List<String>? endpoints,
    String? token,
    String? relaySecret,
    int? lastConnectedAt,
  }) {
    return PairedHostConfig(
      id: id,
      hostName: hostName ?? this.hostName,
      activeEndpoint: activeEndpoint ?? this.activeEndpoint,
      endpoints: endpoints ?? this.endpoints,
      token: token ?? this.token,
      relaySecret: relaySecret ?? this.relaySecret,
      lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'hostName': hostName,
        'activeEndpoint': activeEndpoint,
        'endpoints': endpoints,
        'token': token,
        if (relaySecret.isNotEmpty) 'relaySecret': relaySecret,
        'lastConnectedAt': lastConnectedAt,
      };

  factory PairedHostConfig.fromJson(Map<String, dynamic> json) {
    final hostName = (json['hostName'] ?? 'PC').toString();
    final activeEndpoint = (json['activeEndpoint'] ?? '').toString();
    final id = (json['id']?.toString().isNotEmpty == true)
        ? json['id'].toString()
        : hostName;
    return PairedHostConfig(
      id: id,
      hostName: hostName,
      activeEndpoint: activeEndpoint,
      endpoints: (json['endpoints'] as List? ?? const []).map((e) => e.toString()).toList(),
      token: (json['token'] ?? '').toString(),
      relaySecret: (json['relaySecret'] ?? '').toString(),
      lastConnectedAt: (json['lastConnectedAt'] as num?)?.toInt() ?? 0,
    );
  }
}

class AgentDescriptor {
  final String id;
  final String kind;
  final String displayName;
  final bool available;

  const AgentDescriptor({
    required this.id,
    required this.kind,
    required this.displayName,
    required this.available,
  });

  factory AgentDescriptor.fromJson(Map<String, dynamic> json) => AgentDescriptor(
        id: (json['id'] ?? '').toString(),
        kind: (json['kind'] ?? '').toString(),
        displayName: (json['displayName'] ?? '').toString(),
        available: json['available'] == true,
      );
}

class BridgeWorkspace {
  final String id;
  final String agentId;
  final String title;
  final String path;
  final List<String> sessionIds;
  final String createdAt;
  final String updatedAt;

  const BridgeWorkspace({
    required this.id,
    required this.agentId,
    required this.title,
    required this.path,
    required this.sessionIds,
    required this.createdAt,
    required this.updatedAt,
  });

  factory BridgeWorkspace.fromJson(Map<String, dynamic> json) => BridgeWorkspace(
        id: (json['id'] ?? '').toString(),
        agentId: (json['agentId'] ?? '').toString(),
        title: (json['title'] ?? '').toString(),
        path: (json['path'] ?? '').toString(),
        sessionIds: (json['sessionIds'] as List? ?? const []).map((e) => e.toString()).toList(),
        createdAt: (json['createdAt'] ?? '').toString(),
        updatedAt: (json['updatedAt'] ?? '').toString(),
      );
}

class BridgeSessionSummary {
  final String id;
  final String? attachedToThreadId;
  final String agentId;
  final String? workspaceId;
  final String title;
  final String? cwd;
  final int updatedAt;
  final bool running;
  final bool blank;
  final bool archived;
  final bool pinned;

  const BridgeSessionSummary({
    required this.id,
    this.attachedToThreadId,
    required this.agentId,
    this.workspaceId,
    required this.title,
    this.cwd,
    required this.updatedAt,
    required this.running,
    required this.blank,
    required this.archived,
    required this.pinned,
  });

  BridgeSessionSummary copyWith({
    String? workspaceId,
    String? title,
    int? updatedAt,
    bool? running,
    bool? blank,
    bool? archived,
    bool? pinned,
  }) {
    return BridgeSessionSummary(
      id: id,
      attachedToThreadId: attachedToThreadId,
      agentId: agentId,
      workspaceId: workspaceId ?? this.workspaceId,
      title: title ?? this.title,
      cwd: cwd,
      updatedAt: updatedAt ?? this.updatedAt,
      running: running ?? this.running,
      blank: blank ?? this.blank,
      archived: archived ?? this.archived,
      pinned: pinned ?? this.pinned,
    );
  }

  factory BridgeSessionSummary.fromJson(Map<String, dynamic> json) => BridgeSessionSummary(
        attachedToThreadId: json['attachedToThreadId'] as String?,
        id: (json['id'] ?? '').toString(),
        agentId: (json['agentId'] ?? '').toString(),
        workspaceId: json['workspaceId']?.toString(),
        title: (json['title'] ?? '新会话').toString(),
        cwd: json['cwd']?.toString(),
        updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
        running: json['running'] == true,
        blank: json['blank'] == true,
        archived: json['archived'] == true,
        pinned: json['pinned'] == true,
      );
}

class UserQuestionItem {
  final String question;
  final List<String> options;
  final bool isMultiSelect;

  const UserQuestionItem({
    required this.question,
    required this.options,
    this.isMultiSelect = false,
  });

  factory UserQuestionItem.fromJson(Map<String, dynamic> json) {
    final rawOpts = json['options'];
    final opts = <String>[];
    if (rawOpts is List) {
      for (final o in rawOpts) {
        if (o is String && o.trim().isNotEmpty) {
          opts.add(o.trim());
        } else if (o is Map) {
          final label = (o['label'] ?? o['text'] ?? o['value'] ?? '').toString().trim();
          if (label.isNotEmpty) opts.add(label);
        }
      }
    }
    return UserQuestionItem(
      question: (json['question'] ?? '').toString().trim(),
      options: opts,
      isMultiSelect: json['isMultiSelect'] == true || json['is_multi_select'] == true,
    );
  }
}

class MessageBlock {
  final List<ChatFile> files;
  String get displayText => files.fold(text, (value, file) => file.displayText(value));
  final String type; // text | reasoning | tool_call | tool_result | user_question
  final String text;
  final String callId;
  final String name;
  final bool isError;
  final bool truncated;
  final int totalChars;
  final List<UserQuestionItem> questions;
  final bool answered;
  final String? answerSummary;

  const MessageBlock({
    this.files = const [],
    required this.type,
    this.text = '',
    this.callId = '',
    this.name = '',
    this.isError = false,
    this.truncated = false,
    this.totalChars = 0,
    this.questions = const [],
    this.answered = false,
    this.answerSummary,
  });

  static List<UserQuestionItem> parseQuestionsValue(dynamic raw) {
    dynamic decoded = raw;
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        decoded = jsonDecode(raw);
      } catch (_) {
        return const [];
      }
    }
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map>()
        .map((m) => UserQuestionItem.fromJson(m.cast<String, dynamic>()))
        .where((q) => q.question.isNotEmpty)
        .toList();
  }

  factory MessageBlock.fromJson(Map<String, dynamic> json) {
    final type = (json['type'] ?? 'text').toString();
    if (type == 'user_question') {
      return MessageBlock(
        type: 'user_question',
        callId: (json['callId'] ?? '').toString(),
        questions: parseQuestionsValue(json['questions']),
        answered: json['answered'] == true,
        answerSummary: json['answerSummary']?.toString(),
      );
    }
    if (type == 'tool_call') {
      final name = (json['name'] ?? 'tool').toString();
      final preview = (json['argumentsPreview'] ?? '').toString();
      final lower = name.toLowerCase();
      if (lower == 'ask_question' ||
          lower == 'askuserquestion' ||
          lower == 'ask_user_question' ||
          lower == 'request_user_input') {
        try {
          final parsedArgs = jsonDecode(preview);
          if (parsedArgs is Map) {
            final qs = parseQuestionsValue(parsedArgs['questions']);
            if (qs.isNotEmpty) {
              return MessageBlock(
                type: 'user_question',
                callId: (json['callId'] ?? '').toString(),
                name: name,
                questions: qs,
              );
            }
          }
        } catch (_) {}
      }
      return MessageBlock(
        type: type,
        callId: (json['callId'] ?? '').toString(),
        name: name,
        text: preview,
        truncated: json['argumentsTruncated'] == true,
      );
    }
    if (type == 'tool_result') {
      return MessageBlock(
        type: type,
        callId: (json['callId'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        isError: json['isError'] == true,
        text: (json['outputPreview'] ?? '').toString(),
        truncated: json['outputTruncated'] == true,
        totalChars: (json['totalChars'] as num?)?.toInt() ?? 0,
      );
    }
    return MessageBlock(
      type: type,
      files: ChatFile.parse(json['files']),
      text: (json['text'] ?? '').toString(),
    );
  }
}

class BridgeMessage {
  final int seq;
  final int time;
  final String role; // user | assistant | tool | system
  final List<MessageBlock> blocks;
  final bool interrupted;

  const BridgeMessage({
    required this.seq,
    required this.time,
    required this.role,
    required this.blocks,
    this.interrupted = false,
  });

  factory BridgeMessage.fromJson(Map<String, dynamic> json) => BridgeMessage(
        seq: (json['seq'] as num?)?.toInt() ?? 0,
        time: (json['time'] as num?)?.toInt() ?? 0,
        role: (json['role'] ?? 'assistant').toString(),
        blocks: (json['blocks'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(MessageBlock.fromJson)
            .toList(),
        interrupted: json['interrupted'] == true,
      );
}

class MessagesPage {
  final String sessionId;
  final int cursor;
  final List<BridgeMessage> messages;
  final bool hasMore;
  final int? nextBeforeSeq;

  const MessagesPage({
    required this.sessionId,
    required this.cursor,
    required this.messages,
    required this.hasMore,
    this.nextBeforeSeq,
  });

  factory MessagesPage.fromJson(Map<String, dynamic> json) => MessagesPage(
        sessionId: (json['sessionId'] ?? '').toString(),
        cursor: (json['cursor'] as num?)?.toInt() ?? -1,
        messages: (json['messages'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(BridgeMessage.fromJson)
            .toList(),
        hasMore: json['hasMore'] == true,
        nextBeforeSeq: (json['nextBeforeSeq'] as num?)?.toInt(),
      );
}

class PendingApproval {
  final String requestId;
  final String agentId;
  final String sessionId;
  final String toolName;
  final String? callId;
  final String? reason;
  final int createdAt;

  const PendingApproval({
    required this.requestId,
    required this.agentId,
    required this.sessionId,
    required this.toolName,
    this.callId,
    this.reason,
    required this.createdAt,
  });

  factory PendingApproval.fromJson(Map<String, dynamic> json) => PendingApproval(
        requestId: (json['requestId'] ?? '').toString(),
        agentId: (json['agentId'] ?? '').toString(),
        sessionId: (json['sessionId'] ?? '').toString(),
        toolName: (json['toolName'] ?? 'tool').toString(),
        callId: json['callId']?.toString(),
        reason: json['reason']?.toString(),
        createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      );
}

class HostAgentInfo {
  final String id;
  final String displayName;
  final bool installed;
  final bool connected;
  final bool processRunning;
  final bool launchable;
  final String? connectionMode;
  final List<String> connectionModes;
  final String? connectionError;
  bool get enabled => connectionMode != 'off';
  bool get canLaunch => enabled && installed && !connected && launchable;

  const HostAgentInfo({
    required this.id,
    required this.displayName,
    required this.installed,
    required this.connected,
    required this.processRunning,
    required this.launchable,
    this.connectionMode,
    this.connectionModes = const [],
    this.connectionError,
  });

  factory HostAgentInfo.fromJson(Map<String, dynamic> json) => HostAgentInfo(
        id: (json['id'] ?? '').toString(),
        displayName: (json['displayName'] ?? json['id'] ?? '').toString(),
        installed: json['installed'] == true,
        connected: json['connected'] == true,
        processRunning: json['processRunning'] == true,
        launchable: json['launchable'] == true,
        connectionMode: json['connectionMode'] as String?,
        connectionModes: (json['connectionModes'] as List? ?? const []).whereType<String>().toList(),
        connectionError: json['connectionError'] as String?,
      );
}

class TunnelConfig {
  final String provider;
  final String customSubdomain;
  final String token;
  final String customDomain;
  final String publicUrl;
  final String sshHost;
  final int sshPort;
  final int remotePort;

  const TunnelConfig({
    this.provider = 'auto',
    this.customSubdomain = '',
    this.token = '',
    this.customDomain = '',
    this.publicUrl = '',
    this.sshHost = '',
    this.sshPort = 22,
    this.remotePort = 19528,
  });

  TunnelConfig copyWith({
    String? provider,
    String? customSubdomain,
    String? token,
    String? customDomain,
    String? publicUrl,
    String? sshHost,
    int? sshPort,
    int? remotePort,
  }) {
    return TunnelConfig(
      provider: provider ?? this.provider,
      customSubdomain: customSubdomain ?? this.customSubdomain,
      token: token ?? this.token,
      customDomain: customDomain ?? this.customDomain,
      publicUrl: publicUrl ?? this.publicUrl,
      sshHost: sshHost ?? this.sshHost,
      sshPort: sshPort ?? this.sshPort,
      remotePort: remotePort ?? this.remotePort,
    );
  }

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'customSubdomain': customSubdomain,
        'token': token,
        'customDomain': customDomain,
        'publicUrl': publicUrl,
        'sshHost': sshHost,
        'sshPort': sshPort,
        'remotePort': remotePort,
      };

  factory TunnelConfig.fromJson(Map<String, dynamic> json) => TunnelConfig(
        provider: (json['provider'] ?? 'auto').toString(),
        customSubdomain: (json['customSubdomain'] ?? '').toString(),
        token: (json['token'] ?? '').toString(),
        customDomain: (json['customDomain'] ?? '').toString(),
        publicUrl: (json['publicUrl'] ?? '').toString(),
        sshHost: (json['sshHost'] ?? '').toString(),
        sshPort: (json['sshPort'] as num?)?.toInt() ?? 22,
        remotePort: (json['remotePort'] as num?)?.toInt() ?? 19528,
      );
}

class TunnelRuntimeStatus {
  final String state;
  final String activeProvider;
  final String? currentUrl;
  final String? lastError;

  const TunnelRuntimeStatus({
    this.state = 'connecting',
    this.activeProvider = 'auto',
    this.currentUrl,
    this.lastError,
  });

  factory TunnelRuntimeStatus.fromJson(Map<String, dynamic> json) => TunnelRuntimeStatus(
        state: (json['state'] ?? 'connecting').toString(),
        activeProvider: (json['activeProvider'] ?? 'auto').toString(),
        currentUrl: json['currentUrl']?.toString(),
        lastError: json['lastError']?.toString(),
      );
}

class TunnelProviderInfo {
  final String id;
  final String name;
  final String category;
  final String badge;
  final String summary;
  final String requirements;
  final bool available;
  final List<String> fields;

  const TunnelProviderInfo({
    required this.id,
    required this.name,
    required this.category,
    required this.badge,
    required this.summary,
    required this.requirements,
    required this.available,
    required this.fields,
  });

  factory TunnelProviderInfo.fromJson(Map<String, dynamic> json) => TunnelProviderInfo(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? json['id'] ?? '').toString(),
        category: (json['category'] ?? 'free').toString(),
        badge: (json['badge'] ?? '').toString(),
        summary: (json['summary'] ?? '').toString(),
        requirements: (json['requirements'] ?? '').toString(),
        available: json['available'] == true,
        fields: (json['fields'] as List? ?? const []).map((e) => e.toString()).toList(),
      );
}

class HostTunnelInfo {
  final TunnelConfig config;
  final TunnelRuntimeStatus status;
  final int tunnelPort;
  final int localPort;
  final String? tailscaleEndpoint;
  final Map<String, bool> environment;
  final List<TunnelProviderInfo> providers;

  const HostTunnelInfo({
    required this.config,
    required this.status,
    required this.tunnelPort,
    required this.localPort,
    this.tailscaleEndpoint,
    required this.environment,
    required this.providers,
  });

  String get currentProviderName {
    for (final p in providers) {
      if (p.id == config.provider) return p.name;
    }
    return config.provider;
  }

  factory HostTunnelInfo.fromJson(Map<String, dynamic> json) {
    final envRaw = json['environment'];
    final env = <String, bool>{};
    if (envRaw is Map) {
      envRaw.forEach((k, v) {
        env[k.toString()] = v == true;
      });
    }
    return HostTunnelInfo(
      config: TunnelConfig.fromJson(
        (json['config'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{},
      ),
      status: TunnelRuntimeStatus.fromJson(
        (json['status'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{},
      ),
      tunnelPort: (json['tunnelPort'] as num?)?.toInt() ?? 19528,
      localPort: (json['localPort'] as num?)?.toInt() ?? 19527,
      tailscaleEndpoint: json['tailscaleEndpoint']?.toString(),
      environment: env,
      providers: (json['providers'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => TunnelProviderInfo.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }
}

class VoiceAsrConfig {
  final String provider;
  final String providerName;
  final String baseUrl;
  final String model;
  final String apiKey;
  final bool apiKeySet;
  final String apiKeyHint;

  const VoiceAsrConfig({
    this.provider = 'local_sensevoice',
    this.providerName = '',
    this.baseUrl = '',
    this.model = '',
    this.apiKey = '',
    this.apiKeySet = false,
    this.apiKeyHint = '',
  });

  Map<String, dynamic> toRequestJson() => {
        'provider': provider,
        'baseUrl': baseUrl,
        'model': model,
        'apiKey': apiKey,
      };

  factory VoiceAsrConfig.fromJson(Map<String, dynamic> json) => VoiceAsrConfig(
        provider: (json['provider'] ?? 'local_sensevoice').toString(),
        providerName: (json['providerName'] ?? '').toString(),
        baseUrl: (json['baseUrl'] ?? '').toString(),
        model: (json['model'] ?? '').toString(),
        apiKeySet: json['apiKeySet'] == true,
        apiKeyHint: (json['apiKeyHint'] ?? '').toString(),
      );
}

class VoiceAsrProviderInfo {
  final String id;
  final String name;
  final String category;
  final String badge;
  final String summary;
  final String requirements;
  final String defaultBaseUrl;
  final String defaultModel;
  final bool requiresApiKey;
  final bool editableEndpoint;
  final bool available;

  const VoiceAsrProviderInfo({
    required this.id,
    required this.name,
    required this.category,
    required this.badge,
    required this.summary,
    required this.requirements,
    required this.defaultBaseUrl,
    required this.defaultModel,
    required this.requiresApiKey,
    required this.editableEndpoint,
    required this.available,
  });

  factory VoiceAsrProviderInfo.fromJson(Map<String, dynamic> json) => VoiceAsrProviderInfo(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? json['id'] ?? '').toString(),
        category: (json['category'] ?? 'free_cloud').toString(),
        badge: (json['badge'] ?? '').toString(),
        summary: (json['summary'] ?? '').toString(),
        requirements: (json['requirements'] ?? '').toString(),
        defaultBaseUrl: (json['defaultBaseUrl'] ?? '').toString(),
        defaultModel: (json['defaultModel'] ?? '').toString(),
        requiresApiKey: json['requiresApiKey'] == true,
        editableEndpoint: json['editableEndpoint'] == true,
        available: json['available'] == true,
      );
}

class HostVoiceAsrInfo {
  final VoiceAsrConfig config;
  final bool localAvailable;
  final List<VoiceAsrProviderInfo> providers;

  const HostVoiceAsrInfo({
    required this.config,
    required this.localAvailable,
    required this.providers,
  });

  String get currentProviderName {
    if (config.providerName.isNotEmpty) return config.providerName;
    for (final p in providers) {
      if (p.id == config.provider) return p.name;
    }
    return config.provider;
  }

  factory HostVoiceAsrInfo.fromJson(Map<String, dynamic> json) => HostVoiceAsrInfo(
        config: VoiceAsrConfig.fromJson(
          (json['config'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{},
        ),
        localAvailable: json['localAvailable'] == true,
        providers: (json['providers'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => VoiceAsrProviderInfo.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}
