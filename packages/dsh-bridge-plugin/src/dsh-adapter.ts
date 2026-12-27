import { randomUUID } from 'node:crypto'
import type {
  AgentAdapter,
  AgentDescriptor,
  ApprovalDecision,
  BridgeMessage,
  BridgeSessionSummary,
  BridgeWorkspace,
  HubServerEvent,
  MessagesPage,
  ModelCatalogResponse,
  SessionOptions,
  PromptAttachment,
  PendingApproval,
} from '@agent-bridge/protocol'
import {
  extractSessionTitle,
  extractStreamDelta,
  normalizeDshEvent,
  type DshWireEventLike,
} from './dsh-normalizer.js'

/** Minimal structural typing of DeepSeek Harness Cordis Context services so this plugin compiles standalone. */
export interface DshWorkspaceLike {
  readonly id: string
  readonly path: string
  readonly title: string
  readonly sessionIds: readonly string[]
  readonly createdAt: string
  readonly updatedAt: string
}

export interface DshSessionSummaryLike {
  readonly sessionId: string
  readonly updatedAt: number
  readonly running: boolean
  readonly blank: boolean
  readonly origin?: string
  readonly cwd?: string
  readonly projections?: { readonly values?: Record<string, unknown> }
}

export interface DshSessionFollowFrameLike {
  readonly type: string
  readonly event?: DshWireEventLike
  readonly frame?: {
    readonly type: string
    readonly attemptId: string
    readonly chunk?: unknown
  }
}

export interface DshWorkspaceFollowFrameLike {
  readonly type: string
  readonly value?: {
    readonly items: readonly {
      readonly workspaceId: string
      readonly path: string
      readonly title: string
      readonly sessionIds: readonly string[]
      readonly createdAt: string
      readonly updatedAt: string
    }[]
    readonly archivedSessionIds: readonly string[]
    readonly pinnedSessionIds: readonly string[]
  }
  readonly workspace?: {
    readonly workspaceId: string
    readonly path: string
    readonly title: string
    readonly sessionIds: readonly string[]
    readonly createdAt: string
    readonly updatedAt: string
  }
  readonly workspaceId?: string
  readonly workspaceIds?: readonly string[]
  readonly archivedSessionIds?: readonly string[]
  readonly pinnedSessionIds?: readonly string[]
}

export interface DshApprovalRequestLike {
  readonly agent: { readonly id: string }
  readonly toolName: string
  readonly callId?: string
  readonly reason?: string
  readonly signal?: AbortSignal
}

type Selection = { provider: string; model: string }
type DshCatalog = {
  readonly default: Selection
  readonly groups: readonly {
    readonly id: string
    readonly name: string
    readonly models: readonly { readonly id: string; readonly name: string }[]
  }[]
}

interface LiveAgent {
  readonly id: string
  readonly status?: 'running' | 'idle'
  readonly session: unknown
  readonly model: {
    current(): Selection | undefined
    select(selection: Selection): void
  }
}

type PromptPart = { type: 'text'; text: string }
  | { type: 'image'; name: string; mediaType: string; data: string }
  | { type: 'file'; receiptId: string }

interface DshOptionServices {
  readonly attachments?: {
    readImage(ref: unknown): Promise<{ data: Uint8Array }>
    readFileStream(ref: unknown): AsyncIterable<Uint8Array>
  }
  readonly fileUploads?: {
    upload(agent: LiveAgent, file: { data: string; name: string }, signal: AbortSignal): Promise<{ receiptId: string }>
  }
  readonly modelController?: { catalog(): Promise<DshCatalog> }
  readonly llm?: { resolveCallConfig(selection: Selection): Promise<unknown> }
  readonly permissionPresets?: {
    catalog(): { options: SessionOptions['permissions']; defaultPreset: string }
    current(session: unknown): string
    setPreset?(req: { sessionId: string; preset: string }): { currentValue: string }
    set?(session: unknown, name: string): void
  }
}

export interface DshHostContextLike {
  // Cordis exposes optional, profile-specific services through get().
  get?<K extends keyof DshOptionServices>(name: K): DshOptionServices[K]
  readonly sessionController: {
    resolveAgent?(sessionId: string): Promise<{ agent: LiveAgent } | { error: unknown }>
    list(req: Record<string, never>, signal: AbortSignal): Promise<{ readonly items: readonly DshSessionSummaryLike[] }>
    create(req: { readonly workspaceId?: string; readonly cwd?: string }): Promise<{ readonly sessionId: string }>
    rename(req: { readonly sessionId: string; readonly title: string }): Promise<{ readonly title: string; readonly seq: number }>
    prompt(
      req: {
        readonly requestId: string
        readonly sessionId: string
        readonly mode: 'queue' | 'steer'
        readonly content: readonly PromptPart[]
      },
      signal: AbortSignal,
    ): Promise<{ readonly accepted: true }>
    cancel(req: { readonly sessionId: string }): { readonly accepted: true }
    events(
      req: {
        readonly address: { readonly kind: 'session'; readonly sessionId: string }
        readonly beforeSeq?: number
        readonly maxMessages?: number
      },
      signal: AbortSignal,
    ): Promise<{
      readonly cursor: number
      readonly records: readonly { readonly type: 'event'; readonly event: DshWireEventLike }[]
      readonly hasMore: boolean
    }>
    follow(
      req: {
        readonly address: { readonly kind: 'session'; readonly sessionId: string }
        readonly maxMessages?: number
        readonly assistantStream?: true
      },
      signal: AbortSignal,
    ): AsyncIterable<DshSessionFollowFrameLike>
    control(signal: AbortSignal): AsyncIterable<{
      readonly type: string
      readonly sessionId?: string
      readonly changes?: readonly { readonly key: string; readonly val: unknown }[]
    }>
    modelCatalog?(): Promise<DshCatalog>
    selectModel(req: { readonly sessionId: string; readonly provider: string; readonly model: string }): Promise<unknown>
  }
  readonly workspaceController: {
    create(req: { readonly path: string }): Promise<{ readonly workspace: NonNullable<DshWorkspaceFollowFrameLike['workspace']> }>
    delete(req: { readonly workspaceId: string }): Promise<{ readonly deleted: true }>
    archiveSession(req: { readonly sessionId: string; readonly stopActivity?: boolean }): Promise<{ readonly archivedSessionIds: readonly string[] }>
    unarchiveSession(req: { readonly sessionId: string }): Promise<{ readonly archivedSessionIds: readonly string[] }>
    pinSession(req: { readonly sessionId: string }): Promise<{ readonly pinnedSessionIds: readonly string[] }>
    unpinSession(req: { readonly sessionId: string }): Promise<{ readonly pinnedSessionIds: readonly string[] }>
    follow(signal: AbortSignal): AsyncIterable<DshWorkspaceFollowFrameLike>
  }
  readonly workspaceRegistry: {
    list(): readonly DshWorkspaceLike[]
    readonly archivedSessionIds: readonly string[]
    readonly pinnedSessionIds: readonly string[]
  }
  on(event: string, listener: (...args: unknown[]) => unknown, options?: Record<string, unknown>): () => void
  logger?: { warn(msg: string): void; info?(msg: string): void }
}

interface PendingApprovalEntry {
  readonly approval: PendingApproval
  readonly resolve: (outcome: 'allowed-once' | 'rejected') => void
}

export class DeepSeekHarnessAdapter implements AgentAdapter {
  readonly descriptor: AgentDescriptor = {
    id: 'deepseek-harness',
    kind: 'deepseek-harness',
    displayName: 'DeepSeek Harness',
    available: true,
    capabilities: {
      createWorkspace: true,
      deleteWorkspace: true,
      createSession: true,
      deleteSession: true,
      renameSession: true,
      pinSession: true,
      streamDelta: true,
      approvals: true,
      modelSelection: true,
    },
  }

  private readonly pendingApprovals = new Map<string, PendingApprovalEntry>()
  private readonly sessionCache = new Map<string, BridgeSessionSummary>()
  private globalEmit?: (event: HubServerEvent) => void

  constructor(private readonly ctx: DshHostContextLike) {}

  private workspaceOfSession(sessionId: string): string | undefined {
    for (const ws of this.ctx.workspaceRegistry.list()) {
      if (ws.sessionIds.includes(sessionId)) return ws.id
    }
    return undefined
  }

  private toBridgeWorkspace(ws: {
    readonly id?: string
    readonly workspaceId?: string
    readonly path: string
    readonly title: string
    readonly sessionIds: readonly string[]
    readonly createdAt: string
    readonly updatedAt: string
  }): BridgeWorkspace {
    const archived = new Set(this.ctx.workspaceRegistry.archivedSessionIds)
    return {
      id: ws.id ?? ws.workspaceId ?? '',
      agentId: this.descriptor.id,
      title: ws.title,
      path: ws.path,
      sessionIds: ws.sessionIds.filter(id => !archived.has(id)),
      createdAt: ws.createdAt,
      updatedAt: ws.updatedAt,
    }
  }

  private toBridgeSession(item: DshSessionSummaryLike): BridgeSessionSummary {
    const archived = this.ctx.workspaceRegistry.archivedSessionIds.includes(item.sessionId)
    const pinned = this.ctx.workspaceRegistry.pinnedSessionIds.includes(item.sessionId)
    const summary: BridgeSessionSummary = {
      id: item.sessionId,
      agentId: this.descriptor.id,
      workspaceId: this.workspaceOfSession(item.sessionId),
      title: extractSessionTitle(item.projections, item.cwd, item.sessionId),
      ...(item.cwd ? { cwd: item.cwd } : {}),
      updatedAt: item.updatedAt,
      running: item.running,
      blank: item.blank,
      archived,
      pinned,
    }
    this.sessionCache.set(summary.id, summary)
    return summary
  }

  async listWorkspaces(): Promise<readonly BridgeWorkspace[]> {
    return this.ctx.workspaceRegistry.list().map(ws => this.toBridgeWorkspace(ws))
  }

  async listSessions(signal?: AbortSignal): Promise<readonly BridgeSessionSummary[]> {
    const ctrl = signal ?? new AbortController().signal
    const res = await this.ctx.sessionController.list({}, ctrl)
    const archivedSet = new Set(this.ctx.workspaceRegistry.archivedSessionIds)
    return res.items
      .filter(item => item.origin !== 'subagent' && !archivedSet.has(item.sessionId))
      .map(item => this.toBridgeSession(item))
  }

  listPendingApprovals(): readonly PendingApproval[] {
    return [...this.pendingApprovals.values()].map(e => e.approval)
  }

  async createWorkspace(path: string): Promise<BridgeWorkspace> {
    const res = await this.ctx.workspaceController.create({ path })
    return this.toBridgeWorkspace(res.workspace)
  }

  async deleteWorkspace(workspaceId: string): Promise<void> {
    await this.ctx.workspaceController.delete({ workspaceId })
  }

  async createSession(
    options: { readonly workspaceId?: string; readonly cwd?: string },
    signal?: AbortSignal,
  ): Promise<BridgeSessionSummary> {
    const created = await this.ctx.sessionController.create({
      ...(options.workspaceId ? { workspaceId: options.workspaceId } : {}),
      ...(options.cwd && !options.workspaceId ? { cwd: options.cwd } : {}),
    })
    const sessions = await this.listSessions(signal)
    const found = sessions.find(s => s.id === created.sessionId)
    if (found) return found
    const fallback: BridgeSessionSummary = {
      id: created.sessionId,
      agentId: this.descriptor.id,
      workspaceId: options.workspaceId ?? this.workspaceOfSession(created.sessionId),
      title: extractSessionTitle(undefined, options.cwd, created.sessionId),
      ...(options.cwd ? { cwd: options.cwd } : {}),
      updatedAt: Date.now(),
      running: false,
      blank: true,
      archived: false,
      pinned: false,
    }
    this.sessionCache.set(fallback.id, fallback)
    return fallback
  }

  async deleteSession(sessionId: string): Promise<void> {
    // Archiving with stopActivity=true cancels running work and immediately removes the
    // session from the DeepSeek Harness desktop sidebar via WorkspaceRegistry.
    await this.ctx.workspaceController.archiveSession({
      sessionId,
      stopActivity: true,
    })
    this.sessionCache.delete(sessionId)
  }

  async renameSession(sessionId: string, title: string): Promise<{ readonly title: string }> {
    const res = await this.ctx.sessionController.rename({ sessionId, title })
    const cached = this.sessionCache.get(sessionId)
    if (cached) {
      const updated: BridgeSessionSummary = { ...cached, title: res.title }
      this.sessionCache.set(sessionId, updated)
      this.globalEmit?.({ type: 'session.upsert', session: updated })
    }
    return { title: res.title }
  }

  async setPinSession(sessionId: string, pinned: boolean): Promise<void> {
    if (pinned) {
      await this.ctx.workspaceController.pinSession({ sessionId })
    } else {
      await this.ctx.workspaceController.unpinSession({ sessionId })
    }
  }

  async getMessagesPage(
    sessionId: string,
    options: { readonly beforeSeq?: number; readonly limit?: number },
    signal?: AbortSignal,
  ): Promise<MessagesPage> {
    const page = await this.ctx.sessionController.events(
      {
        address: { kind: 'session', sessionId },
        ...(options.beforeSeq !== undefined ? { beforeSeq: options.beforeSeq } : {}),
        maxMessages: options.limit ?? 25,
      },
      signal ?? new AbortController().signal,
    )
    const messages: BridgeMessage[] = []
    let earliestSeq: number | undefined
    for (const rec of page.records) {
      if (earliestSeq === undefined || rec.event.seq < earliestSeq) {
        earliestSeq = rec.event.seq
      }
      const normalized = normalizeDshEvent(rec.event, false)
      if (normalized) messages.push(normalized)
    }
    return {
      sessionId,
      cursor: page.cursor,
      messages,
      hasMore: page.hasMore,
      ...(page.hasMore && earliestSeq !== undefined ? { nextBeforeSeq: earliestSeq } : {}),
    }
  }

  async getMessageDetail(
    sessionId: string,
    seq: number,
    signal?: AbortSignal,
  ): Promise<BridgeMessage | null> {
    const page = await this.ctx.sessionController.events(
      {
        address: { kind: 'session', sessionId },
        beforeSeq: seq + 1,
        maxMessages: 2,
      },
      signal ?? new AbortController().signal,
    )
    const hit = page.records.find(r => r.event.seq === seq)
    if (!hit) return null
    return normalizeDshEvent(hit.event, true)
  }

  async readAttachment(sessionId: string, seq: number, index: number): Promise<{ data: string }> {
    const store = this.ctx.get?.('attachments')
    if (!store || !Number.isSafeInteger(seq) || !Number.isSafeInteger(index)) throw new Error('无法读取附件')
    const page = await this.ctx.sessionController.events({
      address: { kind: 'session', sessionId }, beforeSeq: seq + 1, maxMessages: 2,
    }, new AbortController().signal)
    const event = page.records.find(r => r.event.seq === seq)?.event
    if (!event || !normalizeDshEvent(event)?.blocks.some(b => b.type === 'text' && b.text.includes(`(roam-dsh:${index}/`))) {
      throw new Error('对话里找不到该附件')
    }
    const data = event.data as Record<string, unknown>
    const message = (event.type === 'assistant/message' ? data.message ?? data : data) as Record<string, unknown>
    const part = Array.isArray(message.content) ? message.content[index] : undefined
    if (!part?.attachment || !['file', 'image'].includes(part.type)) throw new Error('附件已不可用')
    const limit = 16 * 1024 * 1024
    if (part.attachment.bytes > limit) throw new Error('文件超过 16 MB')
    const chunks: Uint8Array[] = []
    let size = 0
    const stream = part.type === 'image'
      ? [(await store.readImage(part.attachment)).data]
      : store.readFileStream(part.attachment)
    for await (const bytes of stream) {
      size += bytes.length
      if (size > limit) throw new Error('文件超过 16 MB')
      chunks.push(bytes)
    }
    return { data: Buffer.concat(chunks).toString('base64') }
  }

  async sendMessage(
    sessionId: string,
    text: string,
    options?: { readonly requestId?: string; readonly mode?: 'queue' | 'steer'; readonly files?: readonly PromptAttachment[] },
    signal?: AbortSignal,
  ): Promise<{ readonly accepted: true }> {
    const content: PromptPart[] = [{ type: 'text', text }]
    const abort = signal ?? new AbortController().signal
    if (options?.files?.length) {
      const agent = await this.liveAgent(sessionId)
      for (const { name, data, mediaType } of options.files) {
        if (mediaType?.startsWith('image/')) {
          content.push({ type: 'image', name, data, mediaType })
        } else {
          const uploads = this.ctx.get?.('fileUploads')
          if (!uploads) throw new Error('当前 DeepSeek Harness 不支持上传文件')
          const { receiptId } = await uploads.upload(agent, { name, data }, abort)
          content.push({ type: 'file', receiptId })
        }
      }
    }
    return await this.ctx.sessionController.prompt(
      {
        requestId: options?.requestId ?? randomUUID(),
        sessionId,
        mode: options?.mode ?? 'queue',
        content,
      },
      abort,
    )
  }

  async cancelSession(sessionId: string): Promise<void> {
    this.ctx.sessionController.cancel({ sessionId })
  }

  async getModelCatalog(): Promise<ModelCatalogResponse> {
    const catalog = await (this.ctx.get?.('modelController')?.catalog() ?? this.ctx.sessionController.modelCatalog?.())
    if (!catalog) throw new Error('当前 DeepSeek Harness 未提供模型目录')
    const models = catalog.groups.flatMap(g =>
      g.models.map(m => ({
        provider: g.id,
        model: m.id,
        label: `${g.name} / ${m.name}`,
      })),
    )
    return {
      current: { provider: catalog.default.provider, model: catalog.default.model },
      models,
    }
  }

  private async liveAgent(sessionId: string): Promise<LiveAgent> {
    if (!sessionId || this.ctx.workspaceRegistry.archivedSessionIds.includes(sessionId)) {
      throw new Error('对话不存在或已归档')
    }
    const result = await this.ctx.sessionController.resolveAgent?.(sessionId)
    if (!result || !('agent' in result) || result.agent.id !== sessionId) {
      throw new Error('无法恢复指定对话，请检查 DeepSeek Harness 版本和运行状态')
    }
    return result.agent
  }

  async getSessionOptions(sessionId?: string): Promise<SessionOptions> {
    const agent = sessionId ? await this.liveAgent(sessionId) : undefined
    const presets = this.ctx.get?.('permissionPresets')
    const permissions = presets?.catalog()
    let catalog: ModelCatalogResponse
    let modelError: string | undefined
    try {
      catalog = await this.getModelCatalog()
    } catch {
      catalog = { models: [] }
      modelError = '无法读取 DeepSeek Harness 模型目录，请检查登录状态与插件版本'
    }
    const selected = agent ? agent.model.current() : catalog.current
    return {
      models: catalog.models,
      current: selected && { provider: selected.provider, model: selected.model },
      modelError,
      permissions: permissions?.options.filter(p => p.value !== 'custom') ?? [],
      permission: agent ? presets?.current(agent.session) : permissions?.defaultPreset,
    }
  }

  async selectModel(sessionId: string, provider: string, model: string): Promise<void> {
    const catalog = await this.getModelCatalog()
    if (!catalog.models.some(m => m.provider === provider && m.model === model)) {
      throw new Error('该模型已不可用，请刷新模型列表')
    }
    try {
      await this.ctx.get?.('llm')?.resolveCallConfig({ provider, model })
    } catch {
      throw new Error('模型服务不可用，请检查桌面端的配置和登录状态')
    }
    // sessionController.selectModel also changes the host default.
    const agent = await this.liveAgent(sessionId)
    if (agent.status === 'running') throw new Error('请等当前回复结束后再切换')
    agent.model.select({ provider, model })
    const applied = agent.model.current()
    if (applied?.provider !== provider || applied.model !== model) throw new Error('对话模型未生效')
  }

  async selectPermission(sessionId: string, preset: string): Promise<void> {
    const presets = this.ctx.get?.('permissionPresets')
    if (!presets || preset === 'custom' || !presets.catalog().options.some(p => p.value === preset)) {
      throw new Error('该权限预设不可用，请刷新权限列表')
    }
    const agent = await this.liveAgent(sessionId)
    if (agent.status === 'running') throw new Error('请等当前回复结束后再切换')
    if (presets.setPreset) {
      const applied = presets.setPreset({ sessionId, preset })
      if (applied.currentValue !== preset) throw new Error('对话权限未生效')
    } else if (presets.set) {
      // Harness 0.2 uses a live Session object instead of a Remote request.
      presets.set(agent.session, preset)
    } else {
      throw new Error('当前 DeepSeek Harness 不支持对话权限切换')
    }
    if (presets.current(agent.session) !== preset) {
      throw new Error('对话权限未生效')
    }
  }

  async respondApproval(requestId: string, decision: ApprovalDecision): Promise<boolean> {
    const entry = this.pendingApprovals.get(requestId)
    if (!entry) return false
    this.pendingApprovals.delete(requestId)
    entry.resolve(decision === 'allow' ? 'allowed-once' : 'rejected')
    return true
  }

  startGlobalSync(emit: (event: HubServerEvent) => void): () => void {
    this.globalEmit = emit
    const abort = new AbortController()
    const disposers: (() => void)[] = []

    // 1. Live Session lifecycle events from SessionController
    disposers.push(this.ctx.on('api-session/added', (summaryObj: unknown) => {
      const summary = summaryObj as DshSessionSummaryLike
      if (!summary || summary.origin === 'subagent') return
      if (this.ctx.workspaceRegistry.archivedSessionIds.includes(summary.sessionId)) return
      emit({ type: 'session.upsert', session: this.toBridgeSession(summary) })
    }))

    disposers.push(this.ctx.on('api-session/removed', (sessionId: unknown) => {
      if (typeof sessionId !== 'string') return
      this.sessionCache.delete(sessionId)
      emit({ type: 'session.remove', agentId: this.descriptor.id, sessionId })
    }))

    disposers.push(this.ctx.on('api-session/status', (sessionId: unknown, running: unknown) => {
      if (typeof sessionId !== 'string' || typeof running !== 'boolean') return
      const cached = this.sessionCache.get(sessionId)
      if (cached) {
        this.sessionCache.set(sessionId, { ...cached, running })
      }
      emit({ type: 'session.status', agentId: this.descriptor.id, sessionId, running })
    }))

    disposers.push(this.ctx.on('api-session/activity', (sessionId: unknown, updatedAt: unknown) => {
      if (typeof sessionId !== 'string' || typeof updatedAt !== 'number') return
      const cached = this.sessionCache.get(sessionId)
      if (cached) {
        const updated: BridgeSessionSummary = { ...cached, updatedAt, blank: false }
        this.sessionCache.set(sessionId, updated)
        emit({ type: 'session.upsert', session: updated })
      }
    }))

    disposers.push(this.ctx.on('api-session/error', (sessionId: unknown, message: unknown) => {
      if (typeof sessionId !== 'string' || typeof message !== 'string') return
      emit({ type: 'session.error', agentId: this.descriptor.id, sessionId, message })
    }))

    // 2. Live Workspace & Archive / Pin stream from WorkspaceController
    let knownArchived = new Set(this.ctx.workspaceRegistry.archivedSessionIds)
    let knownPinned = new Set(this.ctx.workspaceRegistry.pinnedSessionIds)
    void (async () => {
      try {
        for await (const frame of this.ctx.workspaceController.follow(abort.signal)) {
          if (abort.signal.aborted) break
          if (frame.type === 'baseline' && frame.value) {
            knownArchived = new Set(frame.value.archivedSessionIds)
            knownPinned = new Set(frame.value.pinnedSessionIds)
          } else if (frame.type === 'upsert' && frame.workspace) {
            emit({ type: 'workspace.upsert', workspace: this.toBridgeWorkspace(frame.workspace) })
            // Re-sync workspaceId for any newly attached sessions in cache
            for (const sid of frame.workspace.sessionIds) {
              const cached = this.sessionCache.get(sid)
              if (cached && cached.workspaceId !== frame.workspace.workspaceId) {
                const updated: BridgeSessionSummary = { ...cached, workspaceId: frame.workspace.workspaceId }
                this.sessionCache.set(sid, updated)
                emit({ type: 'session.upsert', session: updated })
              }
            }
          } else if (frame.type === 'remove' && frame.workspaceId) {
            emit({ type: 'workspace.remove', agentId: this.descriptor.id, workspaceId: frame.workspaceId })
          } else if (frame.type === 'order' && frame.workspaceIds) {
            emit({ type: 'workspace.order', agentId: this.descriptor.id, workspaceIds: frame.workspaceIds })
          } else if (frame.type === 'archived' && frame.archivedSessionIds) {
            const nextArchived = new Set(frame.archivedSessionIds)
            for (const sid of nextArchived) {
              if (!knownArchived.has(sid)) {
                this.sessionCache.delete(sid)
                emit({ type: 'session.remove', agentId: this.descriptor.id, sessionId: sid })
              }
            }
            knownArchived = nextArchived
          } else if (frame.type === 'pinned' && frame.pinnedSessionIds) {
            const nextPinned = new Set(frame.pinnedSessionIds)
            for (const [sid, cached] of this.sessionCache) {
              const nowPinned = nextPinned.has(sid)
              if (cached.pinned !== nowPinned) {
                const updated: BridgeSessionSummary = { ...cached, pinned: nowPinned }
                this.sessionCache.set(sid, updated)
                emit({ type: 'session.upsert', session: updated })
              }
            }
            knownPinned = nextPinned
          }
        }
      } catch (err) {
        if (!abort.signal.aborted) {
          this.ctx.logger?.warn(`dsh-bridge: workspace follow stopped: ${String(err)}`)
        }
      }
    })()

    // 3. Live Session projection updates (e.g., auto-generated titles on desktop)
    void (async () => {
      try {
        for await (const frame of this.ctx.sessionController.control(abort.signal)) {
          if (abort.signal.aborted) break
          if (frame.type === 'projection' && frame.sessionId && Array.isArray(frame.changes)) {
            const titleChange = frame.changes.find(c => c.key === 'sessionTitle' || c.key === 'title')
            if (titleChange) {
              const cached = this.sessionCache.get(frame.sessionId)
              if (cached) {
                const nextTitle = extractSessionTitle(
                  { values: { [titleChange.key]: titleChange.val } },
                  cached.cwd,
                  cached.id,
                )
                if (nextTitle !== cached.title) {
                  const updated: BridgeSessionSummary = { ...cached, title: nextTitle }
                  this.sessionCache.set(cached.id, updated)
                  emit({ type: 'session.upsert', session: updated })
                }
              }
            }
          }
        }
      } catch (err) {
        if (!abort.signal.aborted) {
          this.ctx.logger?.warn(`dsh-bridge: control follow stopped: ${String(err)}`)
        }
      }
    })()

    // 4. Non-intrusive race waterfall for tool approvals (desktop OR mobile wins)
    disposers.push(this.ctx.on('approval/request', (reqObj: unknown, nextObj: unknown) => {
      const req = reqObj as DshApprovalRequestLike
      const next = nextObj as () => Promise<string>
      const desktopPromise = Promise.resolve().then(() => next())
      const requestId = randomUUID()
      const approval: PendingApproval = {
        requestId,
        agentId: this.descriptor.id,
        sessionId: req.agent.id,
        toolName: req.toolName,
        ...(req.callId ? { callId: req.callId } : {}),
        ...(req.reason ? { reason: req.reason } : {}),
        createdAt: Date.now(),
      }

      let settleMobile: ((outcome: 'allowed-once' | 'rejected') => void) | undefined
      const mobilePromise = new Promise<'allowed-once' | 'rejected'>((resolve) => {
        settleMobile = resolve
      })

      this.pendingApprovals.set(requestId, {
        approval,
        resolve: (outcome) => settleMobile?.(outcome),
      })
      emit({ type: 'approval.requested', approval })

      const cleanup = (outcome: string): void => {
        if (this.pendingApprovals.delete(requestId)) {
          emit({ type: 'approval.resolved', requestId, outcome })
        }
      }

      const onAbort = (): void => {
        cleanup('cancelled')
      }
      req.signal?.addEventListener('abort', onAbort, { once: true })

      return Promise.race([
        desktopPromise.then((outcome) => {
          req.signal?.removeEventListener('abort', onAbort)
          cleanup(outcome)
          return outcome
        }),
        mobilePromise.then((outcome) => {
          req.signal?.removeEventListener('abort', onAbort)
          emit({ type: 'approval.resolved', requestId, outcome })
          return outcome
        }),
      ])
    }, { global: true, prepend: true }))

    return () => {
      abort.abort()
      for (const dispose of disposers) dispose()
      this.pendingApprovals.clear()
      this.globalEmit = undefined
    }
  }

  followSession(sessionId: string, emit: (event: HubServerEvent) => void): () => void {
    const abort = new AbortController()
    void (async () => {
      try {
        for await (const frame of this.ctx.sessionController.follow(
          {
            address: { kind: 'session', sessionId },
            maxMessages: 1,
            assistantStream: true,
          },
          abort.signal,
        )) {
          if (abort.signal.aborted) break
          if (frame.type === 'event' && frame.event) {
            const normalized = normalizeDshEvent(frame.event, false)
            if (normalized) {
              emit({
                type: 'message.committed',
                agentId: this.descriptor.id,
                sessionId,
                message: normalized,
              })
            }
          } else if (frame.type === 'assistant-stream' && frame.frame) {
            const sf = frame.frame
            if (sf.type === 'start') {
              emit({
                type: 'message.stream_start',
                agentId: this.descriptor.id,
                sessionId,
                attemptId: sf.attemptId,
              })
            } else if (sf.type === 'chunk') {
              const delta = extractStreamDelta(sf.chunk)
              if (delta) {
                emit({
                  type: 'message.stream_delta',
                  agentId: this.descriptor.id,
                  sessionId,
                  attemptId: sf.attemptId,
                  channel: delta.channel,
                  delta: delta.delta,
                })
              }
            } else if (sf.type === 'end') {
              emit({
                type: 'message.stream_end',
                agentId: this.descriptor.id,
                sessionId,
                attemptId: sf.attemptId,
              })
            }
          }
        }
      } catch (err) {
        if (!abort.signal.aborted) {
          this.ctx.logger?.warn(`dsh-bridge: session follow (${sessionId}) ended: ${String(err)}`)
        }
      }
    })()

    return () => {
      abort.abort()
    }
  }
}
