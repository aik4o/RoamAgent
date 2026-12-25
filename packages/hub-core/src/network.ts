import { networkInterfaces } from 'node:os'

interface ScoredAddress {
  readonly address: string
  readonly name: string
  readonly score: number
}

const VIRTUAL_ADAPTER_RE = /vethernet|wsl|hyper-v|vmware|virtualbox|vbox|docker|loopback|tailscale|zerotier|utun|tun|tap|bluetooth/i
const TUNNEL_ADAPTER_RE = /tailscale|zerotier|wireguard|easytier/i

function scoreInterface(name: string, address: string): number {
  let score = 0
  if (address.startsWith('192.168.')) score += 40
  else if (address.startsWith('10.')) score += 30
  else if (/^172\.(1[6-9]|2\d|3[01])\./.test(address)) score += 25
  else if (address.startsWith('100.')) score += 22 // Tailscale / CGNAT overlay

  if (/wi-?fi|wlan|wireless|以太网|ethernet/i.test(name)) score += 20
  if (TUNNEL_ADAPTER_RE.test(name)) score += 15
  if (VIRTUAL_ADAPTER_RE.test(name) && !TUNNEL_ADAPTER_RE.test(name)) score -= 50
  return score
}

/**
 * Discover candidate reachable endpoints for mobile devices:
 * optional publicUrl first, followed by local LAN & overlay (Tailscale/EasyTier) IPv4 addresses.
 */
export function discoverEndpoints(port: number, publicUrl?: string): string[] {
  const endpoints: string[] = []
  if (publicUrl && publicUrl.trim().length > 0) {
    endpoints.push(publicUrl.trim().replace(/\/+$/, ''))
  }

  const ifaces = networkInterfaces()
  const scored: ScoredAddress[] = []
  for (const [name, entries] of Object.entries(ifaces)) {
    if (!entries) continue
    for (const entry of entries) {
      if (entry.family !== 'IPv4' || entry.internal) continue
      scored.push({
        address: entry.address,
        name,
        score: scoreInterface(name, entry.address),
      })
    }
  }
  scored.sort((a, b) => b.score - a.score || a.address.localeCompare(b.address))

  for (const item of scored) {
    const url = `http://${item.address}:${String(port)}`
    if (!endpoints.includes(url)) endpoints.push(url)
  }

  if (endpoints.length === 0) {
    endpoints.push(`http://127.0.0.1:${String(port)}`)
  }
  return endpoints
}

export function isLoopbackRemote(remoteAddress: string | undefined): boolean {
  if (!remoteAddress) return false
  return remoteAddress === '127.0.0.1'
    || remoteAddress === '::1'
    || remoteAddress === '::ffff:127.0.0.1'
}
