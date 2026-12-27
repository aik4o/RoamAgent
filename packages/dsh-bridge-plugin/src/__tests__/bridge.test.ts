import { describe, it } from 'node:test'
import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { WebSocket } from 'ws'
import { AgentBridgeHub } from '@agent-bridge/hub-core'
import type { HubServerEvent, MessagesPage, HubSnapshot } from '@agent-bridge/protocol'
import {
  DeepSeekHarnessAdapter,
  type DshHostContextLike,
  type DshSessionFollowFrameLike,
  type DshSessionSummaryLike,
  type DshWorkspaceFollowFrameLike,
  type DshWorkspaceLike,
} from '../dsh-adapter.js'

class AsyncQueue<T> {
  private readonly items: T[] = []
  private readonly waiters: ((value: IteratorResult<T>) => void)[] = []
  private closed = false

  push(item: T): void {
    if (this.closed) return
    const waiter = this.waiters.shift()
    if (waiter) waiter({ value: item, done: false })
    else this.items.push(item)
  }

  close(): void {
    this.closed = true
    while (this.waiters.length > 0) {
      this.waiters.shift()!({ value: undefined as never, done: true })
    }
  }

  async *stream(signal: AbortSignal): AsyncIterable<T> {
    const onAbort = () => this.close()
    signal.addEventListener('abort', onAbort, { once: true })
    try {
      while (true) {
        if (this.items.length > 0) {
          yield this.items.shift()!
          continue
        }
        if (this.closed || signal.aborted) break
        const next = await new Promise<IteratorResult<T>>(resolve => {
          this.waiters.push(resolve)
        })
        if (next.done) break
        yield next.value
      }
    } finally {
      signal.removeEventListener('abort', onAbort)
    }
  }
}

function createMockDshContext() {
  const emitter = new EventEmitter()
  const workspaceQueue = new AsyncQueue<DshWorkspaceFollowFrameLike>()
  const sessionQueues = new Map<string, AsyncQueue<DshSessionFollowFrameLike>>()
  const controlQueue = new AsyncQueue<{ type: string; sessionId?: string; changes?: { key: string; val: unknown }[] }>()

  const workspaces: DshWorkspaceLike[] = [
    {
      id: 'ws-1',
      path: 'E:/demo-project',
      title: 'demo-project',
      sessionIds: ['sess-1'],
      createdAt: '2026-12-24T00:00:00.000Z',
      updatedAt: '2026-12-24T00:00:00.000Z',
    },
  ]
  const archivedSessionIds: string[] = []
  const pinnedSessionIds: string[] = []

  const sessions = new Map<string, DshSessionSummaryLike>([
    [
      'sess-1',
      {
        sessionId: 'sess-1',
        updatedAt: 1000,
        running: false,
        blank: false,
        cwd: 'E:/demo-project',
        projections: { values: { sessionTitle: '历史长会话' } },
      },
    ],
  ])

  const longOutput = 'X'.repeat(5000)
  const historyEvents = new Map<string, { type: 'event'; event: { type: string; seq: number; time: number; data: unknown } }[]>([
    [
      'sess-1',
      [
        { type: 'event', event: { type: 'user/message', seq: 0, time: 100, data: { source: { kind: 'user' }, content: [{ type: 'text', text: '第一条消息' }] } } },
        { type: 'event', event: { type: 'assistant/message', seq: 1, time: 110, data: { message: { content: [{ type: 'text', text: '第一条回复' }], reasoning: '先思考一下' } } } },
        { type: 'event', event: { type: 'tool/result', seq: 2, time: 120, data: { message: { toolCallId: 'c1', toolName: 'read_file', isError: false, content: [{ type: 'text', text: longOutput }] } } } },
        { type: 'event', event: { type: 'user/message', seq: 3, time: 130, data: { source: { kind: 'user' }, content: [{ type: 'text', text: '最新一条消息' }] } } },
      ],
    ],
  ])

  let seqCounter = 2
  const desktopOps: string[] = []

  const ctx: DshHostContextLike = {
    workspaceRegistry: {
      list: () => workspaces,
      get archivedSessionIds() { return archivedSessionIds },
      get pinnedSessionIds() { return pinnedSessionIds },
    },
    workspaceController: {
      async create({ path }) {
        const ws = {
          workspaceId: `ws-${workspaces.length + 1}`,
          path,
          title: path.split(/[\\/]+/).filter(Boolean).at(-1) ?? 'ws',
          sessionIds: [] as string[],
          createdAt: new Date().toISOString(),
          updatedAt: new Date().toISOString(),
        }
        workspaces.push({ id: ws.workspaceId, ...ws })
        desktopOps.push(`workspace.create:${ws.workspaceId}`)
        workspaceQueue.push({ type: 'upsert', workspace: ws })
        return { workspace: ws }
      },
      async delete({ workspaceId }) {
        const idx = workspaces.findIndex(w => w.id === workspaceId)
        if (idx >= 0) workspaces.splice(idx, 1)
        desktopOps.push(`workspace.delete:${workspaceId}`)
        workspaceQueue.push({ type: 'remove', workspaceId })
        return { deleted: true }
      },
      async archiveSession({ sessionId, stopActivity }) {
        desktopOps.push(`session.archive:${sessionId}:stop=${String(stopActivity)}`)
        if (!archivedSessionIds.includes(sessionId)) archivedSessionIds.push(sessionId)
        workspaceQueue.push({ type: 'archived', archivedSessionIds: [...archivedSessionIds] })
        return { archivedSessionIds: [...archivedSessionIds] }
      },
      async unarchiveSession({ sessionId }) {
        const idx = archivedSessionIds.indexOf(sessionId)
        if (idx >= 0) archivedSessionIds.splice(idx, 1)
        return { archivedSessionIds: [...archivedSessionIds] }
      },
      async pinSession({ sessionId }) {
        if (!pinnedSessionIds.includes(sessionId)) pinnedSessionIds.unshift(sessionId)
        workspaceQueue.push({ type: 'pinned', pinnedSessionIds: [...pinnedSessionIds] })
        return { pinnedSessionIds: [...pinnedSessionIds] }
      },
      async unpinSession({ sessionId }) {
        const idx = pinnedSessionIds.indexOf(sessionId)
        if (idx >= 0) pinnedSessionIds.splice(idx, 1)
        workspaceQueue.push({ type: 'pinned', pinnedSessionIds: [...pinnedSessionIds] })
        return { pinnedSessionIds: [...pinnedSessionIds] }
      },
      follow(signal) {
        return workspaceQueue.stream(signal)
      },
    },
    sessionController: {
      async list() {
        return { items: [...sessions.values()] }
      },
      async create({ workspaceId, cwd }) {
        const sessionId = `sess-${seqCounter++}`
        desktopOps.push(`session.create:${sessionId}:ws=${workspaceId ?? ''}`)
        const ws = workspaces.find(w => w.id === workspaceId)
        const summary: DshSessionSummaryLike = {
          sessionId,
          updatedAt: Date.now(),
          running: false,
          blank: true,
          cwd: ws?.path ?? cwd ?? 'E:/demo-project',
          projections: { values: { sessionTitle: `新建会话 ${sessionId}` } },
        }
        sessions.set(sessionId, summary)
        historyEvents.set(sessionId, [])
        if (ws) {
          (ws.sessionIds as string[]).unshift(sessionId)
          workspaceQueue.push({
            type: 'upsert',
            workspace: {
              workspaceId: ws.id,
              path: ws.path,
              title: ws.title,
              sessionIds: [...ws.sessionIds],
              createdAt: ws.createdAt,
              updatedAt: ws.updatedAt,
            },
          })
        }
        emitter.emit('api-session/added', summary)
        return { sessionId }
      },
      async rename({ sessionId, title }) {
        desktopOps.push(`session.rename:${sessionId}:${title}`)
        const existing = sessions.get(sessionId)
        if (existing) {
          sessions.set(sessionId, { ...existing, projections: { values: { sessionTitle: title } } })
        }
        return { title, seq: 99 }
      },
      async prompt({ sessionId, content }) {
        const text = content[0]?.type === 'text' ? content[0].text : ''
        desktopOps.push(`session.prompt:${sessionId}:${text}`)
        const q = sessionQueues.get(sessionId)
        const list = historyEvents.get(sessionId) ?? []
        const userSeq = list.length
        const userEvt = {
          type: 'event' as const,
          event: { type: 'user/message', seq: userSeq, time: Date.now(), data: { source: { kind: 'user' }, content: [{ type: 'text', text }] } },
        }
        list.push(userEvt)
        historyEvents.set(sessionId, list)
        q?.push(userEvt)
        q?.push({ type: 'assistant-stream', frame: { type: 'start', attemptId: 'att-1' } })
        q?.push({ type: 'assistant-stream', frame: { type: 'chunk', attemptId: 'att-1', chunk: { type: 'text-delta', delta: '收到: ' } } })
        q?.push({ type: 'assistant-stream', frame: { type: 'chunk', attemptId: 'att-1', chunk: { type: 'text-delta', delta: text } } })
        q?.push({ type: 'assistant-stream', frame: { type: 'end', attemptId: 'att-1' } })
        return { accepted: true }
      },
      cancel({ sessionId }) {
        desktopOps.push(`session.cancel:${sessionId}`)
        return { accepted: true }
      },
      async events({ address, beforeSeq, maxMessages = 25 }) {
        const all = historyEvents.get(address.sessionId) ?? []
        const end = beforeSeq === undefined ? all.length : Math.min(all.length, beforeSeq)
        const start = Math.max(0, end - maxMessages)
        return {
          cursor: all.length - 1,
          records: all.slice(start, end),
          hasMore: start > 0,
        }
      },
      follow({ address }, signal) {
        let q = sessionQueues.get(address.sessionId)
        if (!q) {
          q = new AsyncQueue<DshSessionFollowFrameLike>()
          sessionQueues.set(address.sessionId, q)
        }
        return q.stream(signal)
      },
      control(signal) {
        return controlQueue.stream(signal)
      },
      async modelCatalog() {
        return {
          default: { provider: 'deepseek', model: 'deepseek-chat' },
          groups: [{ id: 'deepseek', name: 'DeepSeek', models: [{ id: 'deepseek-chat', name: 'DeepSeek Chat' }] }],
        }
      },
      async selectModel() {
        return { selected: { provider: 'deepseek', model: 'deepseek-chat' } }
      },
    },
    on(event, listener) {
      emitter.on(event, listener)
      return () => emitter.off(event, listener)
    },
  }

  return { ctx, desktopOps, emitter }
}

function waitForEvent(
  events: HubServerEvent[],
  predicate: (e: HubServerEvent) => boolean,
  timeoutMs = 2000,
): Promise<HubServerEvent> {
  const existing = events.find(predicate)
  if (existing) return Promise.resolve(existing)
  return new Promise((resolve, reject) => {
    const start = Date.now()
    const timer = setInterval(() => {
      const hit = events.find(predicate)
      if (hit) {
        clearInterval(timer)
        resolve(hit)
      } else if (Date.now() - start > timeoutMs) {
        clearInterval(timer)
        reject(new Error(`Timed out waiting for WS event. Seen: ${events.map(e => e.type).join(', ')}`))
      }
    }, 15)
  })
}

describe('AgentBridgeHub + DeepSeekHarnessAdapter end-to-end sync', () => {
  it('supports QR pairing, bidirectional create/delete session sync, pagination, truncation, and streaming', async () => {
    const { ctx, desktopOps } = createMockDshContext()
    const hub = new AgentBridgeHub({ host: '127.0.0.1', port: 0, log: () => {} })
    const adapter = new DeepSeekHarnessAdapter(ctx)
    hub.registerAdapter(adapter)

    const { port } = await hub.start()
    const base = `http://127.0.0.1:${String(port)}`
    const receivedEvents: HubServerEvent[] = []
    let ws: WebSocket | undefined

    try {
      // 1. Pairing page renders QR SVG on localhost
      const pairPageRes = await fetch(`${base}/pair`)
      assert.equal(pairPageRes.status, 200)
      const html = await pairPageRes.text()
      assert.match(html, /<svg/)

      // 2. Mobile scans QR payload -> exchanges pairToken for persistent Bearer token
      const payload = hub.getPairingPayload()
      const pairRes = await fetch(`${base}/api/v1/pair`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ pairToken: payload.pairToken, deviceName: 'Pixel 9' }),
      })
      assert.equal(pairRes.status, 200)
      const { token } = (await pairRes.json()) as { token: string }
      assert.ok(token.length > 20)

      // 3. Connect WebSocket & receive initial snapshot
      ws = new WebSocket(`ws://127.0.0.1:${String(port)}/ws/v1/stream?token=${encodeURIComponent(token)}`)
      ws.on('message', (raw) => {
        receivedEvents.push(JSON.parse(raw.toString('utf8')) as HubServerEvent)
      })
      const snapEvent = await waitForEvent(receivedEvents, e => e.type === 'snapshot')
      assert.equal(snapEvent.type, 'snapshot')
      const snapshot: HubSnapshot = snapEvent.snapshot
      assert.equal(snapshot.workspaces.length, 1)
      assert.equal(snapshot.sessions.length, 1)
      assert.equal(snapshot.sessions[0]!.title, '历史长会话')

      // 4. Paginated history: fetch latest 2 messages only (no full history dump) & verify large tool output truncation
      const page1Res = await fetch(`${base}/api/v1/agents/deepseek-harness/sessions/sess-1/messages?limit=2`, {
        headers: { authorization: `Bearer ${token}` },
      })
      assert.equal(page1Res.status, 200)
      const page1 = (await page1Res.json()) as MessagesPage
      assert.equal(page1.hasMore, true)
      assert.equal(page1.messages.length, 2)
      const toolMsg = page1.messages.find(m => m.role === 'tool')
      assert.ok(toolMsg)
      const toolBlock = toolMsg.blocks[0]!
      assert.equal(toolBlock.type, 'tool_result')
      assert.equal(toolBlock.outputTruncated, true)
      assert.equal(toolBlock.totalChars, 5000)

      // Fetch full untruncated detail on demand
      const detailRes = await fetch(`${base}/api/v1/agents/deepseek-harness/sessions/sess-1/messages/2`, {
        headers: { authorization: `Bearer ${token}` },
      })
      const { message: fullMsg } = (await detailRes.json()) as { message: { blocks: { outputPreview: string; outputTruncated: boolean }[] } }
      assert.equal(fullMsg.blocks[0]!.outputTruncated, false)
      assert.equal(fullMsg.blocks[0]!.outputPreview.length, 5000)

      // Fetch older page via nextBeforeSeq
      const page2Res = await fetch(
        `${base}/api/v1/agents/deepseek-harness/sessions/sess-1/messages?limit=2&beforeSeq=${String(page1.nextBeforeSeq)}`,
        { headers: { authorization: `Bearer ${token}` } },
      )
      const page2 = (await page2Res.json()) as MessagesPage
      assert.equal(page2.hasMore, false)
      assert.equal(page2.messages.length, 2)

      // 5. Mobile creates a session -> Desktop SessionController creates it & broadcasts session.upsert!
      const createRes = await fetch(`${base}/api/v1/agents/deepseek-harness/sessions`, {
        method: 'POST',
        headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
        body: JSON.stringify({ workspaceId: 'ws-1' }),
      })
      assert.equal(createRes.status, 201)
      const { session: created } = (await createRes.json()) as { session: { id: string } }
      assert.ok(desktopOps.includes(`session.create:${created.id}:ws=ws-1`))
      await waitForEvent(receivedEvents, e => e.type === 'session.upsert' && e.session.id === created.id)

      // 6. Subscribe to new session -> send message -> receive real-time stream deltas
      ws.send(JSON.stringify({ type: 'session.subscribe', agentId: 'deepseek-harness', sessionId: created.id }))
      await new Promise(r => setTimeout(r, 40))

      const sendRes = await fetch(`${base}/api/v1/agents/deepseek-harness/sessions/${created.id}/messages`, {
        method: 'POST',
        headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
        body: JSON.stringify({ text: '你好世界' }),
      })
      assert.equal(sendRes.status, 200)
      await waitForEvent(
        receivedEvents,
        e => e.type === 'message.stream_delta' && e.sessionId === created.id && e.delta === '你好世界',
      )

      // 7. Mobile deletes the session -> Desktop WorkspaceController archives/stops it & broadcasts session.remove!
      const delRes = await fetch(`${base}/api/v1/agents/deepseek-harness/sessions/${created.id}`, {
        method: 'DELETE',
        headers: { authorization: `Bearer ${token}` },
      })
      assert.equal(delRes.status, 200)
      assert.ok(desktopOps.includes(`session.archive:${created.id}:stop=true`))
      await waitForEvent(receivedEvents, e => e.type === 'session.remove' && e.sessionId === created.id)
    } finally {
      ws?.close()
      await hub.stop()
    }
  })
})

describe('DSH session files', () => {
  it('stages a file for the target agent and sends images as native image parts', async () => {
    const { ctx } = createMockDshContext()
    let content: unknown
    const services = {
      llm: undefined, modelController: undefined, permissionPresets: undefined,
      attachments: {
        async readImage() { return { data: Uint8Array.of(1, 2) } },
        async *readFileStream() { yield Uint8Array.of(3, 4) },
      },
      fileUploads: {
        async upload(agent: { id: string }, file: { name: string }) {
          assert.equal(agent.id, 'target')
          assert.equal(file.name, 'a.txt')
          return { receiptId: 'ticket' }
        },
      },
    }
    const adapter = new DeepSeekHarnessAdapter({
      ...ctx, get: key => services[key],
      sessionController: {
        ...ctx.sessionController,
        async resolveAgent(id) { return { agent: { id, session: id, model: { current: () => undefined, select() {} } } } },
        async prompt(request) { content = request.content; return { accepted: true } },
        async events() {
          return { records: [{ type: 'event', event: { seq: 10, time: 1, type: 'user/message', data: { content: [
            { type: 'image', attachment: { mediaType: 'image/png', bytes: 2 } },
            { type: 'file', attachment: { name: 'a.txt', bytes: 2 } },
          ] } } }], cursor: 10, hasMore: false }
        },
      },
    })
    const image = { name: 'test.png', mediaType: 'image/png', data: 'AQI=' }
    await adapter.sendMessage('target', 'hi', { files: [image, { name: 'a.txt', data: 'AwQ=' }] })
    assert.deepEqual(content, [{ type: 'text', text: 'hi' }, { type: 'image', ...image }, { type: 'file', receiptId: 'ticket' }])
    assert.deepEqual(await adapter.readAttachment('target', 10, 0), { data: 'AQI=' })
    assert.deepEqual(await adapter.readAttachment('target', 10, 1), { data: 'AwQ=' })
    await assert.rejects(adapter.readAttachment('target', 10, 2))
    await assert.rejects(adapter.readAttachment('target', 11, 0))
  })
})

describe('DSH conversation settings', () => {
  it('uses the 0.2 session catalog and confirms the live Session permission', async () => {
    const { ctx } = createMockDshContext()
    const session = { preset: 'read' }
    const services = {
      attachments: undefined,
      fileUploads: undefined,
      modelController: undefined,
      llm: undefined,
      permissionPresets: {
        catalog: () => ({ defaultPreset: 'read', options: [{ value: 'edit', name: 'Edit' }] }),
        current: () => session.preset,
        set(target: unknown, preset: string) {
          assert.equal(target, session)
          session.preset = preset
        },
      },
    }
    const adapter = new DeepSeekHarnessAdapter({
      ...ctx,
      get: name => services[name],
      sessionController: {
        ...ctx.sessionController,
        async resolveAgent(id) {
          return { agent: { id, session, model: { current: () => undefined, select() {} } } }
        },
      },
    })
    assert.equal((await adapter.getSessionOptions()).models[0]?.model, 'deepseek-chat')
    await adapter.selectPermission('first', 'edit')
    assert.equal((await adapter.getSessionOptions('first')).permission, 'edit')
  })

  it('uses the 0.3 catalog and changes only the resolved live agent', async () => {
    const { ctx } = createMockDshContext()
    const a = { provider: 'p', model: 'a' }
    const b = { provider: 'p', model: 'b' }
    const state = new Map(['first', 'other'].map(id => [id, { model: a, permission: 'read' }]))
    const services = {
      attachments: undefined,
      fileUploads: undefined,
      llm: { async resolveCallConfig() {} },
      modelController: {
        async catalog() {
          return { default: a, groups: [{ id: 'p', name: 'Provider', models: [{id:'a',name:'A'}, {id:'b',name:'B'}] }] }
        },
      },
      permissionPresets: {
        catalog: () => ({ defaultPreset: 'read', options: [{value:'read',name:'Read'}, {value:'edit',name:'Edit'}] }),
        current: (session: unknown) => state.get(String(session))!.permission,
        setPreset({sessionId, preset}: {sessionId: string; preset: string}) {
          state.get(sessionId)!.permission = preset
          return { currentValue: preset }
        },
      },
    }
    const adapter = new DeepSeekHarnessAdapter({
      ...ctx,
      get: name => services[name],
      sessionController: {
        ...ctx.sessionController,
        modelCatalog: undefined,
        async selectModel() { throw new Error('global selection must remain unchanged') },
        async resolveAgent(id) {
          const session = state.get(id)
          if (!session) return {error: 'not found'}
          return {agent: {id, session: id, model: {
            current: () => session.model,
            select: selection => { session.model = selection },
          }}}
        },
      },
    })
    assert.equal((await adapter.getSessionOptions()).models.length, 2)
    await adapter.selectModel('first','p','b')
    await adapter.selectPermission('first','edit')
    const first = await adapter.getSessionOptions('first')
    assert.deepEqual(first.current, b)
    assert.equal(first.permission, 'edit')
    assert.deepEqual(state.get('other'), {model: a, permission: 'read'})
    await assert.rejects(adapter.selectPermission('first','custom'))
    await assert.rejects(adapter.selectModel('first','other','a'))
    await assert.rejects(adapter.selectPermission('missing','edit'))
    assert.deepEqual(state.get('first'), { model: b, permission: 'edit' })
  })
})
