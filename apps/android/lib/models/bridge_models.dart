import 'dart:convert';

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
  final int lastConnectedAt;

  const PairedHostConfig({
    required this.id,
    required this.hostName,
    required this.activeEndpoint,
    required this.endpoints,
    required this.token,
    this.lastConnectedAt = 0,
  });

  PairedHostConfig copyWith({
    String? hostName,
    String? activeEndpoint,
    List<String>? endpoints,
    String? token,
    int? lastConnectedAt,
  }) {
    return PairedHostConfig(
      id: id,
      hostName: hostName ?? this.hostName,
      activeEndpoint: activeEndpoint ?? this.activeEndpoint,
      endpoints: endpoints ?? this.endpoints,
      token: token ?? this.token,
      lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'hostName': hostName,
        'activeEndpoint': activeEndpoint,
        'endpoints': endpoints,
        'token': token,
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

class MessageBlock {
  final String type; // text | reasoning | tool_call | tool_result
  final String text;
  final String callId;
  final String name;
  final bool isError;
  final bool truncated;
  final int totalChars;

  const MessageBlock({
    required this.type,
    this.text = '',
    this.callId = '',
    this.name = '',
    this.isError = false,
    this.truncated = false,
    this.totalChars = 0,
  });

  factory MessageBlock.fromJson(Map<String, dynamic> json) {
    final type = (json['type'] ?? 'text').toString();
    if (type == 'tool_call') {
      return MessageBlock(
        type: type,
        callId: (json['callId'] ?? '').toString(),
        name: (json['name'] ?? 'tool').toString(),
        text: (json['argumentsPreview'] ?? '').toString(),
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

  const HostAgentInfo({
    required this.id,
    required this.displayName,
    required this.installed,
    required this.connected,
    required this.processRunning,
    required this.launchable,
  });

  factory HostAgentInfo.fromJson(Map<String, dynamic> json) => HostAgentInfo(
        id: (json['id'] ?? '').toString(),
        displayName: (json['displayName'] ?? json['id'] ?? '').toString(),
        installed: json['installed'] == true,
        connected: json['connected'] == true,
        processRunning: json['processRunning'] == true,
        launchable: json['launchable'] == true,
      );
}
