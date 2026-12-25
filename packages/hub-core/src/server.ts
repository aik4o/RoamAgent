import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http'
import type { AddressInfo } from 'node:net'
import { hostname } from 'node:os'
import { WebSocketServer, WebSocket } from 'ws'
import type {
  AgentAdapter,
  ApprovalDecision,
  HubClientCommand,
  HubServerEvent,
  HubSnapshot,
  QrPairingPayload,
} from '@agent-bridge/protocol'
import { PairingAuthStore } from './auth.js'
import { discoverEndpoints, isLoopbackRemote } from './network.js'
import { encodePairingUri, renderPairingPageHtml, renderTerminalQr } from './pairing-page.js'

export interface HubServerOptions {
  /** Bind host; defaults to '0.0.0.0' so LAN Android phones can reach the Hub. */
  readonly host?: string
  /** Bind port; defaults to 19527 (0 for OS-assigned in tests). */
  readonly port?: number
  /** Optional public URL (e.g., Cloudflare Tunnel / Tailscale HTTPS) included in the QR code. */
  readonly publicUrl?: string
  /** File path for persisting paired device tokens across restarts. */
  readonly authStorePath?: string
  /** Custom display host name; defaults to os.hostname(). */
  readonly hostName?: string
  /** Logger callback. */
  readonly log?: (message: string) => void
}

interface ClientContext {
  readonly ws: WebSocket
  readonly deviceId: string
  readonly subscriptions: Set<string> // key = `${agentId}\0${sessionId}`
}

function subKey(agentId: string, sessionId: string): string {
  return `${agentId}\0${sessionId}`
}

function parseSubKey(key: string): { agentId: string; sessionId: string } {
  const idx = key.indexOf('\0')
  return { agentId: key.slice(0, idx), sessionId: key.slice(idx + 1) }
}

async function readJsonBody<T>(req: IncomingMessage): Promise<T> {
  const chunks: Buffer[] = []
  let total = 0
  for await (const chunk of req) {
    const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
    total += buf.length
    if (total > 2 * 1024 * 1024) {
      throw new HttpError(413, 'Request body too large')
    }
    chunks.push(buf)
  }
  const raw = Buffer.concat(chunks).toString('utf8').trim()
  if (raw.length === 0) return {} as T
  try {
    return JSON.parse(raw) as T
  } catch {
    throw new HttpError(400, 'Invalid JSON body')
  }
}

class HttpError extends Error {
  constructor(readonly status: number, message: string) {
    super(message)
  }
}

function sendJson(res: ServerResponse, status: number, data: unknown): void {
  const body = JSON.stringify(data)
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'access-control-allow-origin': '*',
    'access-control-allow-headers': 'authorization, content-type',
    'access-control-allow-methods': 'GET, POST, PATCH, DELETE, OPTIONS',
  })
  res.end(body)
}

export class AgentBridgeHub {
  private readonly host: string
  private readonly requestedPort: number
  private readonly publicUrl?: string
  private readonly hostName: string
  private readonly log: (message: string) => void
  private readonly auth: PairingAuthStore
  private readonly adapters = new Map<string, AgentAdapter>()
  private readonly globalDisposers = new Map<string, () => void>()
  private readonly clients = new Set<ClientContext>()
  private readonly activeFollowers = new Map<string, { count: number; dispose: () => void }>()
  private server?: Server
  private wss?: WebSocketServer
  private actualPort?: number

  constructor(options: HubServerOptions = {}) {
    this.host = options.host ?? '0.0.0.0'
    this.requestedPort = options.port ?? 19527
    this.publicUrl = options.publicUrl
    this.hostName = options.hostName ?? hostname()
    this.log = options.log ?? ((msg) => console.log(`[agent-bridge] ${msg}`))
    this.auth = new PairingAuthStore(options.authStorePath)
  }

  get port(): number | undefined {
    return this.actualPort
  }

  get authStore(): PairingAuthStore {
    return this.auth
  }

  registerAdapter(adapter: AgentAdapter): () => void {
    const id = adapter.descriptor.id
    if (this.adapters.has(id)) {
      throw new Error(`Adapter "${id}" is already registered`)
    }
    this.adapters.set(id, adapter)
    const dispose = adapter.startGlobalSync((event) => {
      this.broadcastGlobal(event)
    })
    this.globalDisposers.set(id, dispose)
    return () => {
      this.globalDisposers.get(id)?.()
      this.globalDisposers.delete(id)
      this.adapters.delete(id)
    }
  }

  getPairingPayload(): QrPairingPayload {
    const port = this.actualPort ?? this.requestedPort
    return {
      v: 1,
      hostName: this.hostName,
      endpoints: discoverEndpoints(port, this.publicUrl),
      pairToken: this.auth.getPairToken(),
    }
  }

  getPairingUri(): string {
    return encodePairingUri(this.getPairingPayload())
  }

  async renderTerminalQrCode(): Promise<string> {
    return await renderTerminalQr(this.getPairingPayload())
  }

  async start(): Promise<{ port: number; pairingUrl: string; endpoints: string[] }> {
    const server = createServer((req, res) => {
      void this.handleHttp(req, res).catch((err: unknown) => {
        if (err instanceof HttpError) {
          sendJson(res, err.status, { error: err.message })
          return
        }
        const message = err instanceof Error ? err.message : String(err)
        this.log(`HTTP error: ${message}`)
        if (!res.headersSent) {
          sendJson(res, 500, { error: message })
        }
      })
    })

    const wss = new WebSocketServer({ noServer: true })
    server.on('upgrade', (req, socket, head) => {
      const target = new URL(req.url ?? '/', 'http://localhost')
      if (target.pathname !== '/ws/v1/stream') {
        socket.write('HTTP/1.1 404 Not Found\r\n\r\n')
        socket.destroy()
        return
      }
      const token = target.searchParams.get('token') ?? this.extractBearer(req)
      const device = this.auth.verifyAccessToken(token)
      if (!device) {
        socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n')
        socket.destroy()
        return
      }
      wss.handleUpgrade(req, socket, head, (ws) => {
        this.onWebSocketConnected(ws, device.id)
      })
    })

    await new Promise<void>((resolve, reject) => {
      server.once('error', reject)
      server.listen(this.requestedPort, this.host, () => {
        server.off('error', reject)
        this.actualPort = (server.address() as AddressInfo).port
        resolve()
      })
    })

    this.server = server
    this.wss = wss

    const endpoints = discoverEndpoints(this.actualPort!, this.publicUrl)
    const pairingUrl = `http://127.0.0.1:${String(this.actualPort!)}/pair`
    return { port: this.actualPort!, pairingUrl, endpoints }
  }

  async stop(): Promise<void> {
    for (const entry of this.activeFollowers.values()) {
      entry.dispose()
    }
    this.activeFollowers.clear()

    for (const dispose of this.globalDisposers.values()) {
      dispose()
    }
    this.globalDisposers.clear()

    for (const client of this.clients) {
      client.ws.close(1001, 'Hub shutting down')
    }
    this.clients.clear()

    if (this.wss) {
      await new Promise<void>(resolve => this.wss!.close(() => resolve()))
      this.wss = undefined
    }
    if (this.server) {
      await new Promise<void>(resolve => {
        this.server!.close(() => resolve())
        this.server!.closeAllConnections()
      })
      this.server = undefined
    }
  }

  async buildSnapshot(signal?: AbortSignal): Promise<HubSnapshot> {
    const agents = [...this.adapters.values()].map(a => a.descriptor)
    const workspaces = (await Promise.all(
      [...this.adapters.values()].map(a => a.listWorkspaces(signal)),
    )).flat()
    const sessions = (await Promise.all(
      [...this.adapters.values()].map(a => a.listSessions(signal)),
    )).flat()
    sessions.sort((a, b) => b.updatedAt - a.updatedAt)
    const pendingApprovals = [...this.adapters.values()].flatMap(a => a.listPendingApprovals())
    return {
      hostName: this.hostName,
      agents,
      workspaces,
      sessions,
      pendingApprovals,
    }
  }

  private extractBearer(req: IncomingMessage): string | undefined {
    const header = req.headers.authorization
    if (!header) return undefined
    const match = /^Bearer\s+(.+)$/i.exec(header.trim())
    return match?.[1]
  }

  private requireAuth(req: IncomingMessage): string {
    const token = this.extractBearer(req)
    const device = this.auth.verifyAccessToken(token)
    if (!device) throw new HttpError(401, 'Unauthorized: invalid or missing Bearer token')
    return device.id
  }

  private requireAdapter(agentId: string): AgentAdapter {
    const adapter = this.adapters.get(agentId)
    if (!adapter) throw new HttpError(404, `Agent "${agentId}" not found`)
    return adapter
  }

  private async handleHttp(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const method = req.method ?? 'GET'
    if (method === 'OPTIONS') {
      res.writeHead(204, {
        'access-control-allow-origin': '*',
        'access-control-allow-headers': 'authorization, content-type',
        'access-control-allow-methods': 'GET, POST, PATCH, DELETE, OPTIONS',
      })
      res.end()
      return
    }

    const url = new URL(req.url ?? '/', 'http://localhost')
    const pathname = url.pathname

    // Localhost-only pairing UI & management
    if (method === 'GET' && (pathname === '/' || pathname === '/pair')) {
      if (!isLoopbackRemote(req.socket.remoteAddress)) {
        throw new HttpError(403, 'Pairing page is only accessible from localhost on the host computer')
      }
      const html = await renderPairingPageHtml({
        payload: this.getPairingPayload(),
        devices: this.auth.listDevices(),
        activeClients: this.clients.size,
        agentNames: [...this.adapters.values()].map(a => a.descriptor.displayName),
      })
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' })
      res.end(html)
      return
    }

    if (method === 'POST' && pathname === '/api/v1/local/rotate-pair') {
      if (!isLoopbackRemote(req.socket.remoteAddress)) {
        throw new HttpError(403, 'Localhost only')
      }
      this.auth.rotatePairToken()
      sendJson(res, 200, { ok: true, pairingUri: this.getPairingUri() })
      return
    }

    const revokeMatch = method === 'DELETE' ? /^\/api\/v1\/local\/devices\/([^/]+)$/.exec(pathname) : null
    if (revokeMatch) {
      if (!isLoopbackRemote(req.socket.remoteAddress)) {
        throw new HttpError(403, 'Localhost only')
      }
      const deviceId = decodeURIComponent(revokeMatch[1]!)
      const removed = this.auth.revokeDevice(deviceId)
      if (removed) {
        for (const client of this.clients) {
          if (client.deviceId === deviceId) client.ws.close(4001, 'Device revoked')
        }
      }
      sendJson(res, 200, { removed })
      return
    }

    // Public endpoints (health + QR token exchange)
    if (method === 'GET' && pathname === '/api/v1/health') {
      sendJson(res, 200, {
        ok: true,
        hostName: this.hostName,
        protocolVersion: 1,
        agents: [...this.adapters.values()].map(a => a.descriptor.id),
      })
      return
    }

    if (method === 'POST' && pathname === '/api/v1/pair') {
      const body = await readJsonBody<{ pairToken?: string; deviceName?: string }>(req)
      const paired = this.auth.pairWithToken(body.pairToken ?? '', body.deviceName ?? 'Android')
      if (!paired) {
        throw new HttpError(401, 'Invalid or expired QR pairing token')
      }
      sendJson(res, 200, {
        deviceId: paired.deviceId,
        token: paired.token,
        hostName: this.hostName,
        endpoints: discoverEndpoints(this.actualPort ?? this.requestedPort, this.publicUrl),
      })
      return
    }

    // Authenticated API routes
    this.requireAuth(req)
    const abort = new AbortController()
    req.once('close', () => abort.abort())

    if (method === 'GET' && pathname === '/api/v1/snapshot') {
      sendJson(res, 200, await this.buildSnapshot(abort.signal))
      return
    }

    // POST /api/v1/agents/:agentId/workspaces
    let m = /^\/api\/v1\/agents\/([^/]+)\/workspaces$/.exec(pathname)
    if (m && method === 'POST') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const body = await readJsonBody<{ path?: string }>(req)
      if (!body.path || !body.path.trim()) throw new HttpError(400, 'path is required')
      const workspace = await adapter.createWorkspace(body.path.trim(), abort.signal)
      sendJson(res, 201, { workspace })
      return
    }

    // DELETE /api/v1/agents/:agentId/workspaces/:workspaceId
    m = /^\/api\/v1\/agents\/([^/]+)\/workspaces\/([^/]+)$/.exec(pathname)
    if (m && method === 'DELETE') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      await adapter.deleteWorkspace(decodeURIComponent(m[2]!), abort.signal)
      sendJson(res, 200, { deleted: true })
      return
    }

    // POST /api/v1/agents/:agentId/sessions
    m = /^\/api\/v1\/agents\/([^/]+)\/sessions$/.exec(pathname)
    if (m && method === 'POST') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const body = await readJsonBody<{ workspaceId?: string; cwd?: string }>(req)
      const session = await adapter.createSession(
        { workspaceId: body.workspaceId, cwd: body.cwd },
        abort.signal,
      )
      sendJson(res, 201, { session })
      return
    }

    // DELETE /api/v1/agents/:agentId/sessions/:sessionId
    m = /^\/api\/v1\/agents\/([^/]+)\/sessions\/([^/]+)$/.exec(pathname)
    if (m && method === 'DELETE') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      await adapter.deleteSession(decodeURIComponent(m[2]!), abort.signal)
      sendJson(res, 200, { deleted: true })
      return
    }

    // PATCH /api/v1/agents/:agentId/sessions/:sessionId
    if (m && method === 'PATCH') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const sessionId = decodeURIComponent(m[2]!)
      const body = await readJsonBody<{ title?: string; pinned?: boolean }>(req)
      const result: { title?: string; pinned?: boolean } = {}
      if (typeof body.title === 'string') {
        const renamed = await adapter.renameSession(sessionId, body.title, abort.signal)
        result.title = renamed.title
      }
      if (typeof body.pinned === 'boolean') {
        await adapter.setPinSession(sessionId, body.pinned, abort.signal)
        result.pinned = body.pinned
      }
      sendJson(res, 200, result)
      return
    }

    // GET /api/v1/agents/:agentId/sessions/:sessionId/messages
    m = /^\/api\/v1\/agents\/([^/]+)\/sessions\/([^/]+)\/messages$/.exec(pathname)
    if (m && method === 'GET') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const sessionId = decodeURIComponent(m[2]!)
      const beforeSeqRaw = url.searchParams.get('beforeSeq')
      const limitRaw = url.searchParams.get('limit')
      const beforeSeq = beforeSeqRaw !== null && beforeSeqRaw !== '' ? Number(beforeSeqRaw) : undefined
      const limit = limitRaw !== null && limitRaw !== '' ? Number(limitRaw) : 25
      if (beforeSeq !== undefined && (!Number.isSafeInteger(beforeSeq) || beforeSeq < 0)) {
        throw new HttpError(400, 'Invalid beforeSeq')
      }
      if (!Number.isSafeInteger(limit) || limit < 1 || limit > 100) {
        throw new HttpError(400, 'limit must be between 1 and 100')
      }
      const page = await adapter.getMessagesPage(sessionId, { beforeSeq, limit }, abort.signal)
      sendJson(res, 200, page)
      return
    }

    // POST /api/v1/agents/:agentId/sessions/:sessionId/messages
    if (m && method === 'POST') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const sessionId = decodeURIComponent(m[2]!)
      const body = await readJsonBody<{ text?: string; requestId?: string; mode?: 'queue' | 'steer' }>(req)
      if (!body.text || !body.text.trim()) {
        throw new HttpError(400, 'text must not be empty')
      }
      const ack = await adapter.sendMessage(
        sessionId,
        body.text,
        { requestId: body.requestId, mode: body.mode },
        abort.signal,
      )
      sendJson(res, 200, ack)
      return
    }

    // GET /api/v1/agents/:agentId/sessions/:sessionId/messages/:seq
    m = /^\/api\/v1\/agents\/([^/]+)\/sessions\/([^/]+)\/messages\/(\d+)$/.exec(pathname)
    if (m && method === 'GET') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const sessionId = decodeURIComponent(m[2]!)
      const seq = Number(m[3]!)
      const detail = await adapter.getMessageDetail(sessionId, seq, abort.signal)
      if (!detail) throw new HttpError(404, 'Message not found')
      sendJson(res, 200, { message: detail })
      return
    }

    // POST /api/v1/agents/:agentId/sessions/:sessionId/cancel
    m = /^\/api\/v1\/agents\/([^/]+)\/sessions\/([^/]+)\/cancel$/.exec(pathname)
    if (m && method === 'POST') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      await adapter.cancelSession(decodeURIComponent(m[2]!), abort.signal)
      sendJson(res, 200, { cancelled: true })
      return
    }

    // GET /api/v1/agents/:agentId/models
    m = /^\/api\/v1\/agents\/([^/]+)\/models$/.exec(pathname)
    if (m && method === 'GET') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      if (!adapter.getModelCatalog) {
        sendJson(res, 200, { models: [] })
        return
      }
      sendJson(res, 200, await adapter.getModelCatalog(abort.signal))
      return
    }

    // POST /api/v1/agents/:agentId/sessions/:sessionId/model
    m = /^\/api\/v1\/agents\/([^/]+)\/sessions\/([^/]+)\/model$/.exec(pathname)
    if (m && method === 'POST') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      if (!adapter.selectModel) throw new HttpError(400, 'Model selection is not supported by this agent')
      const body = await readJsonBody<{ provider?: string; model?: string }>(req)
      if (!body.provider || !body.model) throw new HttpError(400, 'provider and model are required')
      await adapter.selectModel(decodeURIComponent(m[2]!), body.provider, body.model, abort.signal)
      sendJson(res, 200, { selected: { provider: body.provider, model: body.model } })
      return
    }

    // POST /api/v1/agents/:agentId/approvals/:requestId
    m = /^\/api\/v1\/agents\/([^/]+)\/approvals\/([^/]+)$/.exec(pathname)
    if (m && method === 'POST') {
      const adapter = this.requireAdapter(decodeURIComponent(m[1]!))
      const requestId = decodeURIComponent(m[2]!)
      const body = await readJsonBody<{ decision?: ApprovalDecision }>(req)
      if (body.decision !== 'allow' && body.decision !== 'reject') {
        throw new HttpError(400, 'decision must be "allow" or "reject"')
      }
      const resolved = await adapter.respondApproval(requestId, body.decision)
      sendJson(res, 200, { resolved })
      return
    }

    throw new HttpError(404, `Route not found: ${method} ${pathname}`)
  }

  private onWebSocketConnected(ws: WebSocket, deviceId: string): void {
    const client: ClientContext = { ws, deviceId, subscriptions: new Set() }
    this.clients.add(client)

    this.sendEvent(ws, { type: 'hello', hostName: this.hostName, protocolVersion: 1 })
    void this.buildSnapshot().then((snapshot) => {
      if (ws.readyState === WebSocket.OPEN) {
        this.sendEvent(ws, { type: 'snapshot', snapshot })
      }
    }).catch((err: unknown) => {
      this.log(`Failed to send initial snapshot: ${String(err)}`)
    })

    ws.on('message', (raw) => {
      try {
        const text = typeof raw === 'string' ? raw : raw.toString('utf8')
        const cmd = JSON.parse(text) as HubClientCommand
        this.handleClientCommand(client, cmd)
      } catch {
        // Ignore malformed client frames.
      }
    })

    ws.on('close', () => {
      for (const key of client.subscriptions) {
        this.releaseSessionFollow(key)
      }
      client.subscriptions.clear()
      this.clients.delete(client)
    })
  }

  private handleClientCommand(client: ClientContext, cmd: HubClientCommand): void {
    switch (cmd.type) {
      case 'ping':
        this.sendEvent(client.ws, { type: 'pong', ts: cmd.ts })
        break
      case 'session.subscribe': {
        const key = subKey(cmd.agentId, cmd.sessionId)
        if (client.subscriptions.has(key)) return
        client.subscriptions.add(key)
        this.retainSessionFollow(key)
        break
      }
      case 'session.unsubscribe': {
        const key = subKey(cmd.agentId, cmd.sessionId)
        if (!client.subscriptions.delete(key)) return
        this.releaseSessionFollow(key)
        break
      }
    }
  }

  private retainSessionFollow(key: string): void {
    const existing = this.activeFollowers.get(key)
    if (existing) {
      existing.count += 1
      return
    }
    const { agentId, sessionId } = parseSubKey(key)
    const adapter = this.adapters.get(agentId)
    if (!adapter) return
    const dispose = adapter.followSession(sessionId, (event) => {
      this.broadcastSession(key, event)
    })
    this.activeFollowers.set(key, { count: 1, dispose })
  }

  private releaseSessionFollow(key: string): void {
    const existing = this.activeFollowers.get(key)
    if (!existing) return
    existing.count -= 1
    if (existing.count <= 0) {
      this.activeFollowers.delete(key)
      existing.dispose()
    }
  }

  private broadcastGlobal(event: HubServerEvent): void {
    const serialized = JSON.stringify(event)
    for (const client of this.clients) {
      if (client.ws.readyState === WebSocket.OPEN) {
        client.ws.send(serialized)
      }
    }
  }

  private broadcastSession(key: string, event: HubServerEvent): void {
    const serialized = JSON.stringify(event)
    for (const client of this.clients) {
      if (client.subscriptions.has(key) && client.ws.readyState === WebSocket.OPEN) {
        client.ws.send(serialized)
      }
    }
  }

  private sendEvent(ws: WebSocket, event: HubServerEvent): void {
    if (ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(event))
    }
  }
}
