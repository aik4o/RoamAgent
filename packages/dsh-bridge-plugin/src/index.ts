import { homedir } from 'node:os'
import { join } from 'node:path'
import { AgentBridgeHub } from '@agent-bridge/hub-core'
import { DeepSeekHarnessAdapter, type DshHostContextLike } from './dsh-adapter.js'
import { RustHubAdapterConnector } from './rust-hub-connector.js'

export const name = 'agent-bridge-dsh'

/**
 * Cordis required services: guaranteed ready before apply() runs inside
 * DeepSeek Harness Desktop or Web profiles.
 */
export const inject = ['sessionController', 'workspaceController', 'workspaceRegistry']

export interface PluginConfig {
  /**
   * 'rust-hub' (default): connect to the standalone Rust AgentBridge Hub at hubUrl.
   * 'embedded': fall back to starting the embedded Node Hub in-process.
   */
  readonly mode?: 'rust-hub' | 'embedded'
  /** Loopback WebSocket URL of the Rust Hub adapter bus (default: ws://127.0.0.1:19527/ws/v1/adapter). */
  readonly hubUrl?: string
  /** Embedded mode only: LAN bind host. */
  readonly host?: string
  /** Embedded mode only: Hub port. */
  readonly port?: number
  /** Embedded mode only: optional external URL. */
  readonly publicUrl?: string
  /** Embedded mode only: print ASCII QR code. */
  readonly printQr?: boolean
}

interface CordisPluginContext extends DshHostContextLike {
  effect(fn: () => void | (() => void | Promise<void>) | Promise<() => void | Promise<void>>, label?: string): unknown
}

export function apply(ctx: CordisPluginContext, config: PluginConfig = {}): void {
  const mode = config.mode ?? 'rust-hub'
  const adapter = new DeepSeekHarnessAdapter(ctx)
  const log = (msg: string): void => {
    if (ctx.logger?.info) ctx.logger.info(`[agent-bridge] ${msg}`)
    else console.log(`[agent-bridge] ${msg}`)
  }

  if (mode === 'rust-hub') {
    const hubWsUrl = config.hubUrl ?? 'ws://127.0.0.1:19527/ws/v1/adapter'
    // The private stdin pipe closes if the Hub is killed during an upgrade.
    if (process.env.ROAM_DSH_MANAGED === '1' && hubWsUrl.endsWith('?cli=1')) {
      ctx.effect(() => {
        const onEnd = (): void => { process.exit(0) }
        process.stdin.once('end', onEnd)
        process.stdin.resume()
        return () => { process.stdin.off('end', onEnd) }
      }, 'agent-bridge.parent')
    }
    const connector = new RustHubAdapterConnector(adapter, { hubWsUrl, log })
    ctx.effect(() => {
      log(`DeepSeek Harness 桥接插件已加载，正在连接 Rust Hub (${hubWsUrl})...`)
      connector.start()
      return () => {
        connector.stop()
      }
    }, 'agent-bridge.rust-connector')
    return
  }

  // Fallback embedded Hub mode
  const authStorePath = join(
    process.env.DSH_HOME ?? join(homedir(), '.dsh'),
    'agent-bridge-devices.json',
  )
  const hub = new AgentBridgeHub({
    host: config.host ?? '0.0.0.0',
    port: config.port ?? 19527,
    publicUrl: config.publicUrl,
    authStorePath,
    log,
  })
  hub.registerAdapter(adapter)

  ctx.effect(async () => {
    const info = await hub.start()
    log(`Embedded AgentBridge Hub listening at ${info.pairingUrl}`)
    if (config.printQr !== false) {
      try {
        console.log(await hub.renderTerminalQrCode())
      } catch {
        // Ignore terminal QR render errors
      }
    }
    return async () => {
      await hub.stop()
    }
  }, 'agent-bridge.embedded-hub')
}

export { DeepSeekHarnessAdapter } from './dsh-adapter.js'
export { RustHubAdapterConnector } from './rust-hub-connector.js'
export { normalizeDshEvent, extractStreamDelta, extractSessionTitle } from './dsh-normalizer.js'
