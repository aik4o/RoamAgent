/**
 * Unified Multi-Agent Control Protocol.
 *
 * Designed so the Hub and Mobile Clients speak ONE clean, paginated,
 * real-time schema regardless of which native desktop agent backs a session
 * (DeepSeek Harness today; Antigravity, Codex, etc. via future adapters).
 */

export type AgentKind = 'deepseek-harness' | 'antigravity' | 'codex' | (string & {})

export interface AgentDescriptor {
  readonly id: string
  readonly kind: AgentKind
  readonly displayName: string
  readonly available: boolean
  readonly capabilities: {
    readonly createWorkspace: boolean
    readonly deleteWorkspace: boolean
    readonly createSession: boolean
    readonly deleteSession: boolean
    readonly renameSession: boolean
    readonly pinSession: boolean
    readonly streamDelta: boolean
    readonly approvals: boolean
    readonly modelSelection: boolean
  }
}

export interface BridgeWorkspace {
  readonly id: string
  readonly agentId: string
  readonly title: string
  readonly path: string
  readonly sessionIds: readonly string[]
  readonly createdAt: string
  readonly updatedAt: string
}

export interface BridgeSessionSummary {
  readonly id: string
  readonly agentId: string
  readonly workspaceId?: string
  readonly title: string
  readonly cwd?: string
  readonly updatedAt: number
  readonly running: boolean
  readonly blank: boolean
  readonly archived: boolean
  readonly pinned: boolean
  readonly model?: string
}

export type MessageRole = 'user' | 'assistant' | 'tool' | 'system'

export interface MessageBlockText {
  readonly type: 'text'
  readonly text: string
}

export interface MessageBlockReasoning {
  readonly type: 'reasoning'
  readonly text: string
}

export interface MessageBlockToolCall {
  readonly type: 'tool_call'
  readonly callId: string
  readonly name: string
  readonly argumentsPreview: string
  readonly argumentsTruncated: boolean
}

export interface MessageBlockToolResult {
  readonly type: 'tool_result'
  readonly callId: string
  readonly name?: string
  readonly isError: boolean
  readonly outputPreview: string
  readonly outputTruncated: boolean
  readonly totalChars: number
}

export type MessageBlock =
  | MessageBlockText
  | MessageBlockReasoning
  | MessageBlockToolCall
  | MessageBlockToolResult

export interface BridgeMessage {
  readonly seq: number
  readonly time: number
  readonly role: MessageRole
  readonly blocks: readonly MessageBlock[]
  readonly interrupted?: boolean
  readonly streaming?: boolean
}

export interface MessagesPage {
  readonly sessionId: string
  readonly cursor: number
  readonly messages: readonly BridgeMessage[]
  readonly hasMore: boolean
  readonly nextBeforeSeq?: number
}

export interface PendingApproval {
  readonly requestId: string
  readonly agentId: string
  readonly sessionId: string
  readonly toolName: string
  readonly callId?: string
  readonly reason?: string
  readonly createdAt: number
}

export type ApprovalDecision = 'allow' | 'reject'

export interface ModelOption {
  readonly provider: string
  readonly model: string
  readonly label: string
}

export interface PromptAttachment {
  readonly name: string
  readonly data: string
  readonly mediaType?: string | null
}

export interface SessionOptions extends ModelCatalogResponse {
  readonly permissions: readonly { value: string; name: string; description?: string }[]
  readonly permission?: string
  readonly modelError?: string
  readonly permissionError?: string
  readonly modelDeferred?: boolean
  readonly permissionDeferred?: boolean
}

export interface ModelCatalogResponse {
  readonly current?: { readonly provider: string; readonly model: string }
  readonly models: readonly ModelOption[]
}

/** Snapshot returned when a client opens or re-syncs the unified workspace view. */
export interface HubSnapshot {
  readonly hostName: string
  readonly agents: readonly AgentDescriptor[]
  readonly workspaces: readonly BridgeWorkspace[]
  readonly sessions: readonly BridgeSessionSummary[]
  readonly pendingApprovals: readonly PendingApproval[]
}

/** Server -> Client real-time WebSocket frames. */
export type HubServerEvent =
  | { readonly type: 'hello'; readonly hostName: string; readonly protocolVersion: 1 }
  | { readonly type: 'snapshot'; readonly snapshot: HubSnapshot }
  | { readonly type: 'workspace.upsert'; readonly workspace: BridgeWorkspace }
  | { readonly type: 'workspace.remove'; readonly agentId: string; readonly workspaceId: string }
  | { readonly type: 'workspace.order'; readonly agentId: string; readonly workspaceIds: readonly string[] }
  | { readonly type: 'session.upsert'; readonly session: BridgeSessionSummary }
  | { readonly type: 'session.remove'; readonly agentId: string; readonly sessionId: string }
  | { readonly type: 'session.status'; readonly agentId: string; readonly sessionId: string; readonly running: boolean }
  | { readonly type: 'session.error'; readonly agentId: string; readonly sessionId: string; readonly message: string }
  | { readonly type: 'message.committed'; readonly agentId: string; readonly sessionId: string; readonly message: BridgeMessage }
  | {
    readonly type: 'message.stream_start'
    readonly agentId: string
    readonly sessionId: string
    readonly attemptId: string
  }
  | {
    readonly type: 'message.stream_delta'
    readonly agentId: string
    readonly sessionId: string
    readonly attemptId: string
    readonly channel: 'text' | 'reasoning'
    readonly delta: string
  }
  | {
    readonly type: 'message.stream_end'
    readonly agentId: string
    readonly sessionId: string
    readonly attemptId: string
  }
  | { readonly type: 'approval.requested'; readonly approval: PendingApproval }
  | { readonly type: 'approval.resolved'; readonly requestId: string; readonly outcome: string }
  | { readonly type: 'pong'; readonly ts: number }

/** Client -> Server WebSocket commands. */
export type HubClientCommand =
  | { readonly type: 'ping'; readonly ts: number }
  | { readonly type: 'session.subscribe'; readonly agentId: string; readonly sessionId: string }
  | { readonly type: 'session.unsubscribe'; readonly agentId: string; readonly sessionId: string }

/** QR code payload scanned by the Android app. */
export interface QrPairingPayload {
  readonly v: 1
  readonly hostName: string
  readonly endpoints: readonly string[]
  readonly pairToken: string
}

/**
 * Standard Adapter contract every native desktop agent implements to plug into
 * the Unified Hub. Operations MUST invoke the live desktop runtime so the
 * desktop UI stays in real-time bidirectional sync.
 */
export interface AgentAdapter {
  readonly descriptor: AgentDescriptor

  listWorkspaces(signal?: AbortSignal): Promise<readonly BridgeWorkspace[]>
  listSessions(signal?: AbortSignal): Promise<readonly BridgeSessionSummary[]>
  listPendingApprovals(): readonly PendingApproval[]

  createWorkspace(path: string, signal?: AbortSignal): Promise<BridgeWorkspace>
  deleteWorkspace(workspaceId: string, signal?: AbortSignal): Promise<void>

  createSession(
    options: { readonly workspaceId?: string; readonly cwd?: string },
    signal?: AbortSignal,
  ): Promise<BridgeSessionSummary>

  /**
   * Delete/archive a session in the live desktop runtime so it immediately
   * disappears from the desktop sidebar (stopping any active turn first).
   */
  deleteSession(sessionId: string, signal?: AbortSignal): Promise<void>

  renameSession(sessionId: string, title: string, signal?: AbortSignal): Promise<{ readonly title: string }>
  setPinSession(sessionId: string, pinned: boolean, signal?: AbortSignal): Promise<void>

  /** Cold-safe backwards pagination — never loads entire long history at once. */
  getMessagesPage(
    sessionId: string,
    options: { readonly beforeSeq?: number; readonly limit?: number },
    signal?: AbortSignal,
  ): Promise<MessagesPage>

  /** Read full untruncated payload of a single message/tool output on demand. */
  getMessageDetail(
    sessionId: string,
    seq: number,
    signal?: AbortSignal,
  ): Promise<BridgeMessage | null>

  sendMessage(
    sessionId: string,
    text: string,
    options?: { readonly requestId?: string; readonly mode?: 'queue' | 'steer'; readonly files?: readonly PromptAttachment[] },
    signal?: AbortSignal,
  ): Promise<{ readonly accepted: true }>

  cancelSession(sessionId: string, signal?: AbortSignal): Promise<void>
  respondApproval(requestId: string, decision: ApprovalDecision): Promise<boolean>

  readAttachment?(sessionId: string, seq: number, index: number): Promise<{ data: string }>
  getSessionOptions?(sessionId?: string): Promise<SessionOptions>
  selectPermission?(sessionId: string, preset: string): Promise<void>
  getModelCatalog?(signal?: AbortSignal): Promise<ModelCatalogResponse>
  selectModel?(sessionId: string, provider: string, model: string, signal?: AbortSignal): Promise<void>

  /** Start streaming live workspace/session events to the Hub. */
  startGlobalSync(emit: (event: HubServerEvent) => void): () => void

  /** Follow a single active session (live events + token deltas) while mobile clients view it. */
  followSession(sessionId: string, emit: (event: HubServerEvent) => void): () => void
}
