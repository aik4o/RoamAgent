import { WebSocket } from 'ws'
import type { AgentAdapter, ApprovalDecision } from '@agent-bridge/protocol'

interface HubToAdapterFrame {
  readonly type: 'rpc.request' | 'session.follow' | 'session.unfollow'
  readonly rpcId?: string
  readonly method?: string
  readonly params?: Record<string, unknown>
  readonly sessionId?: string
}

export interface RustHubConnectorOptions {
  readonly hubWsUrl: string
  readonly log?: (msg: string) => void
}

/**
 * Connects a native in-process AgentAdapter (such as DeepSeekHarnessAdapter)
 * to the central Rust Hub over loopback WebSocket (`/ws/v1/adapter`),
 * with automatic reconnect so DSH and Rust Hub can start in any order.
 */
export class RustHubAdapterConnector {
  private ws?: WebSocket
  private disposed = false
  private reconnectTimer?: ReturnType<typeof setTimeout>
  private globalDispose?: () => void
  private readonly sessionFollowers = new Map<string, () => void>()
  private readonly log: (msg: string) => void

  constructor(
    private readonly adapter: AgentAdapter,
    private readonly options: RustHubConnectorOptions,
  ) {
    this.log = options.log ?? ((m) => console.log(`[dsh-rust-bridge] ${m}`))
  }

  start(): void {
    this.disposed = false
    this.connect()
  }

  stop(): void {
    this.disposed = true
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer)
      this.reconnectTimer = undefined
    }
    this.teardownStreams()
    this.ws?.close()
    this.ws = undefined
  }

  private connect(): void {
    if (this.disposed) return
    const ws = new WebSocket(this.options.hubWsUrl)
    this.ws = ws

    ws.on('open', () => {
      this.log(`Connected to Rust Hub at ${this.options.hubWsUrl}`)
      this.send({
        type: 'adapter.register',
        descriptor: this.adapter.descriptor,
      })
    })

    ws.on('message', (raw) => {
      try {
        const text = typeof raw === 'string' ? raw : raw.toString('utf8')
        const frame = JSON.parse(text) as HubToAdapterFrame
        // The Hub requests the first snapshot only after accepting registration.
        // An unselected desktop must not read or stream sessions during retries.
        if (this.disposed || this.ws !== ws) return
        this.globalDispose ??= this.adapter.startGlobalSync((event) => {
          this.send({ type: 'event.global', event })
        })
        void this.handleFrame(frame)
      } catch {
        // Ignore malformed frame
      }
    })

    ws.on('close', () => {
      this.teardownStreams()
      if (!this.disposed) {
        this.scheduleReconnect()
      }
    })

    ws.on('error', () => {
      // Close event handles reconnect cleanly.
    })
  }

  private scheduleReconnect(): void {
    if (this.disposed || this.reconnectTimer) return
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = undefined
      this.connect()
    }, 2000)
  }

  private teardownStreams(): void {
    this.globalDispose?.()
    this.globalDispose = undefined
    for (const dispose of this.sessionFollowers.values()) {
      dispose()
    }
    this.sessionFollowers.clear()
  }

  private send(payload: unknown): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(payload))
    }
  }

  private async handleFrame(frame: HubToAdapterFrame): Promise<void> {
    if (frame.type === 'session.follow' && frame.sessionId) {
      if (this.sessionFollowers.has(frame.sessionId)) return
      const sid = frame.sessionId
      const dispose = this.adapter.followSession(sid, (event) => {
        this.send({ type: 'event.session', sessionId: sid, event })
      })
      this.sessionFollowers.set(sid, dispose)
      return
    }

    if (frame.type === 'session.unfollow' && frame.sessionId) {
      this.sessionFollowers.get(frame.sessionId)?.()
      this.sessionFollowers.delete(frame.sessionId)
      return
    }

    if (frame.type === 'rpc.request' && frame.rpcId && frame.method) {
      const rpcId = frame.rpcId
      try {
        const result = await this.dispatchRpc(frame.method, frame.params ?? {})
        this.send({ type: 'rpc.response', rpcId, ok: true, result })
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err)
        this.send({ type: 'rpc.response', rpcId, ok: false, error: message })
      }
    }
  }

  private async dispatchRpc(method: string, params: Record<string, unknown>): Promise<unknown> {
    switch (method) {
      case 'listWorkspaces':
        return await this.adapter.listWorkspaces()
      case 'listSessions':
        return await this.adapter.listSessions()
      case 'listPendingApprovals':
        return this.adapter.listPendingApprovals()
      case 'createWorkspace':
        return await this.adapter.createWorkspace(String(params.path ?? ''))
      case 'deleteWorkspace':
        await this.adapter.deleteWorkspace(String(params.workspaceId ?? ''))
        return { deleted: true }
      case 'createSession':
        return await this.adapter.createSession({
          workspaceId: typeof params.workspaceId === 'string' ? params.workspaceId : undefined,
          cwd: typeof params.cwd === 'string' ? params.cwd : undefined,
        })
      case 'deleteSession':
        await this.adapter.deleteSession(String(params.sessionId ?? ''))
        return { deleted: true }
      case 'renameSession':
        return await this.adapter.renameSession(
          String(params.sessionId ?? ''),
          String(params.title ?? ''),
        )
      case 'setPinSession':
        await this.adapter.setPinSession(
          String(params.sessionId ?? ''),
          Boolean(params.pinned),
        )
        return { pinned: Boolean(params.pinned) }
      case 'getMessagesPage':
        return await this.adapter.getMessagesPage(String(params.sessionId ?? ''), {
          beforeSeq: typeof params.beforeSeq === 'number' ? params.beforeSeq : undefined,
          limit: typeof params.limit === 'number' ? params.limit : 25,
        })
      case 'getMessageDetail':
        return await this.adapter.getMessageDetail(
          String(params.sessionId ?? ''),
          Number(params.seq ?? 0),
        )
      case 'readAttachment':
        if (!this.adapter.readAttachment) throw new Error('请更新 DSH 插件')
        return this.adapter.readAttachment(String(params.sessionId ?? ''), Number(params.seq), Number(params.index))
      case 'sendAttachments':
      case 'sendMessage':
        return await this.adapter.sendMessage(
          String(params.sessionId ?? ''),
          String(params.text ?? ''),
          {
            requestId: typeof params.requestId === 'string' ? params.requestId : undefined,
            mode: params.mode === 'steer' ? 'steer' : 'queue',
            files: method === 'sendAttachments' && Array.isArray(params.files) ? params.files : undefined,
          },
        )
      case 'cancelSession':
        await this.adapter.cancelSession(String(params.sessionId ?? ''))
        return { cancelled: true }
      case 'getSessionOptions':
        if (!this.adapter.getSessionOptions) throw new Error('此插件不支持对话设置')
        return this.adapter.getSessionOptions(typeof params.sessionId === 'string' ? params.sessionId : undefined)
      case 'selectPermission':
        if (!this.adapter.selectPermission) throw new Error('此插件不支持切换权限')
        await this.adapter.selectPermission(String(params.sessionId ?? ''), String(params.preset ?? ''))
        return { preset: params.preset }
      case 'getModelCatalog':
        return this.adapter.getModelCatalog
          ? await this.adapter.getModelCatalog()
          : { models: [] }
      case 'selectModel':
        if (!this.adapter.selectModel) throw new Error('此插件不支持切换模型')
        await this.adapter.selectModel(
          String(params.sessionId ?? ''),
          String(params.provider ?? ''),
          String(params.model ?? ''),
        )
        return { selected: { provider: params.provider, model: params.model } }
      case 'respondApproval':
        return await this.adapter.respondApproval(
          String(params.requestId ?? ''),
          (params.decision === 'allow' ? 'allow' : 'reject') as ApprovalDecision,
        )
      default:
        throw new Error(`Unknown adapter RPC method: ${method}`)
    }
  }
}
