import type {
  BridgeMessage,
  MessageBlock,
} from '@agent-bridge/protocol'

const MAX_TOOL_ARG_PREVIEW = 1200
const MAX_TOOL_OUTPUT_PREVIEW = 2000

export interface DshWireEventLike {
  readonly type: string
  readonly seq: number
  readonly time: number
  readonly data: unknown
}

function truncateText(text: string, limit: number): { preview: string; truncated: boolean; total: number } {
  const total = text.length
  if (total <= limit) return { preview: text, truncated: false, total }
  return { preview: text.slice(0, limit), truncated: true, total }
}

function extractTextParts(content: unknown, includeFiles = false): string {
  if (typeof content === 'string') return content
  if (!Array.isArray(content)) return ''
  const parts: string[] = []
  const linked = content.some(p => typeof p?.text === 'string' && p.text.includes('/.agent-bridge/attachments/'))
  for (const [index, part] of content.entries()) {
    if (typeof part === 'string') {
      parts.push(part)
    } else if (part && typeof part === 'object') {
      const obj = part as Record<string, unknown>
      if (obj.type === 'text' && typeof obj.text === 'string') {
        parts.push(obj.text)
      } else if (includeFiles && (obj.type === 'image' || obj.type === 'file') && obj.attachment) {
        if (linked) continue
        const ref = obj.attachment as Record<string, unknown>
        const suffix = String(ref.mediaType ?? 'image/png').split('/').pop()
        const name = String(ref.name ?? (obj.type === 'image' ? 'image.' + suffix : 'file.bin'))
          .replace(/[\\/\[\]\r\n]/g, '_')
        parts.push(`[${name}](roam-dsh:${index}/${encodeURIComponent(name)})`)
      } else if (obj.type === 'image') {
        parts.push('[图片附件]')
      } else if (obj.type === 'file') {
        const name = typeof obj.name === 'string' ? obj.name : '文件'
        parts.push(`[文件: ${name}]`)
      }
    }
  }
  return parts.join('\n')
}

function extractReasoningFromContent(content: unknown): string {
  if (!Array.isArray(content)) return ''
  const parts: string[] = []
  for (const part of content) {
    if (!part || typeof part !== 'object') continue
    const obj = part as Record<string, unknown>
    if ((obj.type === 'reasoning' || obj.type === 'thinking') && typeof obj.text === 'string') {
      parts.push(obj.text)
    } else if ((obj.type === 'reasoning' || obj.type === 'thinking') && typeof obj.thinking === 'string') {
      parts.push(obj.thinking)
    }
  }
  return parts.join('\n')
}

function extractToolCallsFromAssistant(message: Record<string, unknown>, fullDetail: boolean): MessageBlock[] {
  const blocks: MessageBlock[] = []
  const content = message.content
  if (Array.isArray(content)) {
    for (const part of content) {
      if (!part || typeof part !== 'object') continue
      const obj = part as Record<string, unknown>
      if (obj.type === 'tool_use' || obj.type === 'tool_call' || obj.type === 'tool-call') {
        const callId = String(obj.id ?? obj.callId ?? '')
        const name = String(obj.name ?? 'tool')
        const rawArgs = typeof obj.arguments === 'string'
          ? obj.arguments
          : JSON.stringify(obj.input ?? obj.arguments ?? {}, null, 2)
        const cut = fullDetail
          ? { preview: rawArgs, truncated: false }
          : truncateText(rawArgs, MAX_TOOL_ARG_PREVIEW)
        blocks.push({
          type: 'tool_call',
          callId,
          name,
          argumentsPreview: cut.preview,
          argumentsTruncated: cut.truncated,
        })
      }
    }
  }
  const toolCalls = message.toolCalls ?? message.tool_calls
  if (Array.isArray(toolCalls)) {
    for (const call of toolCalls) {
      if (!call || typeof call !== 'object') continue
      const obj = call as Record<string, unknown>
      const fn = (obj.function && typeof obj.function === 'object')
        ? (obj.function as Record<string, unknown>)
        : undefined
      const callId = String(obj.id ?? obj.callId ?? '')
      const name = String(obj.name ?? fn?.name ?? 'tool')
      const rawArgs = typeof obj.arguments === 'string'
        ? obj.arguments
        : typeof fn?.arguments === 'string'
          ? fn.arguments
          : JSON.stringify(obj.arguments ?? {}, null, 2)
      const cut = fullDetail
        ? { preview: rawArgs, truncated: false }
        : truncateText(rawArgs, MAX_TOOL_ARG_PREVIEW)
      blocks.push({
        type: 'tool_call',
        callId,
        name,
        argumentsPreview: cut.preview,
        argumentsTruncated: cut.truncated,
      })
    }
  }
  return blocks
}

/**
 * Convert a single DeepSeek Harness session event into a unified BridgeMessage,
 * or return null for internal lifecycle events (turn/start, step/start, request/header, etc.).
 */
export function normalizeDshEvent(event: DshWireEventLike, fullDetail = false): BridgeMessage | null {
  const data = (event.data && typeof event.data === 'object')
    ? (event.data as Record<string, unknown>)
    : null

  if (event.type === 'user/message' && data) {
    // Filter out internal system injections unless authored by user/retry.
    const source = data.source as Record<string, unknown> | undefined
    const kind = source?.kind
    if (kind !== undefined && kind !== 'user' && kind !== 'retry') {
      return null
    }
    const text = extractTextParts(data.content, true)
    if (!text.trim()) return null
    return {
      seq: event.seq,
      time: event.time,
      role: 'user',
      blocks: [{ type: 'text', text }],
    }
  }

  if (event.type === 'assistant/message' && data) {
    const msg = (data.message && typeof data.message === 'object')
      ? (data.message as Record<string, unknown>)
      : data
    const blocks: MessageBlock[] = []

    const reasoning = typeof msg.reasoning === 'string'
      ? msg.reasoning
      : typeof msg.reasoningContent === 'string'
        ? msg.reasoningContent
        : extractReasoningFromContent(msg.content)
    if (reasoning.trim().length > 0) {
      blocks.push({ type: 'reasoning', text: reasoning })
    }

    const text = extractTextParts(msg.content, true)
    if (text.trim().length > 0) {
      blocks.push({ type: 'text', text })
    }

    blocks.push(...extractToolCallsFromAssistant(msg, fullDetail))

    if (blocks.length === 0) return null
    return {
      seq: event.seq,
      time: event.time,
      role: 'assistant',
      blocks,
      ...(data.interrupted === true ? { interrupted: true } : {}),
    }
  }

  if (event.type === 'tool/call' && data) {
    const callId = String(data.callId ?? '')
    const name = String(data.name ?? 'tool')
    const rawArgs = typeof data.arguments === 'string'
      ? data.arguments
      : JSON.stringify(data.arguments ?? {}, null, 2)
    const cut = fullDetail
      ? { preview: rawArgs, truncated: false }
      : truncateText(rawArgs, MAX_TOOL_ARG_PREVIEW)
    return {
      seq: event.seq,
      time: event.time,
      role: 'assistant',
      blocks: [{
        type: 'tool_call',
        callId,
        name,
        argumentsPreview: cut.preview,
        argumentsTruncated: cut.truncated,
      }],
    }
  }

  if (event.type === 'tool/result' && data) {
    const msg = (data.message && typeof data.message === 'object')
      ? (data.message as Record<string, unknown>)
      : data
    const callId = String(msg.toolCallId ?? msg.callId ?? '')
    const name = typeof msg.toolName === 'string'
      ? msg.toolName
      : typeof msg.name === 'string'
        ? msg.name
        : undefined
    const isError = msg.isError === true || data.error !== undefined
    const rawOutput = extractTextParts(msg.content)
      || (typeof msg.output === 'string' ? msg.output : '')
    const cut = fullDetail
      ? { preview: rawOutput, truncated: false, total: rawOutput.length }
      : truncateText(rawOutput, MAX_TOOL_OUTPUT_PREVIEW)
    return {
      seq: event.seq,
      time: event.time,
      role: 'tool',
      blocks: [{
        type: 'tool_result',
        callId,
        ...(name ? { name } : {}),
        isError,
        outputPreview: cut.preview,
        outputTruncated: cut.truncated,
        totalChars: cut.total,
      }],
    }
  }

  return null
}

/**
 * Extract incremental text or reasoning delta from a DSH assistant-stream chunk.
 */
export function extractStreamDelta(chunk: unknown): { channel: 'text' | 'reasoning'; delta: string } | null {
  if (!chunk || typeof chunk !== 'object') return null
  const obj = chunk as Record<string, unknown>
  const type = typeof obj.type === 'string' ? obj.type : ''

  if (type === 'text-delta' || type === 'text_delta' || type === 'text') {
    const delta = typeof obj.delta === 'string'
      ? obj.delta
      : typeof obj.text === 'string'
        ? obj.text
        : ''
    return delta.length > 0 ? { channel: 'text', delta } : null
  }

  if (
    type === 'reasoning-delta'
    || type === 'reasoning_delta'
    || type === 'thinking-delta'
    || type === 'thinking_delta'
    || type === 'reasoning'
    || type === 'thinking'
  ) {
    const delta = typeof obj.delta === 'string'
      ? obj.delta
      : typeof obj.text === 'string'
        ? obj.text
        : typeof obj.thinking === 'string'
          ? obj.thinking
          : ''
    return delta.length > 0 ? { channel: 'reasoning', delta } : null
  }

  return null
}

/**
 * Extract a human-readable session title from DSH projection hints or fallback cwd/id.
 */
export function extractSessionTitle(
  projections: { readonly values?: Record<string, unknown> } | undefined,
  cwd: string | undefined,
  sessionId: string,
): string {
  const values = projections?.values
  if (values) {
    const titleVal = values.sessionTitle ?? values.title
    if (typeof titleVal === 'string' && titleVal.trim().length > 0) {
      return titleVal.trim()
    }
    if (titleVal && typeof titleVal === 'object') {
      const t = (titleVal as Record<string, unknown>).title
      if (typeof t === 'string' && t.trim().length > 0) return t.trim()
    }
  }
  if (cwd) {
    const parts = cwd.split(/[\\/]+/).filter(Boolean)
    const folder = parts.at(-1)
    if (folder) return `新会话 (${folder})`
  }
  return `会话 ${sessionId.slice(0, 8)}`
}
