import { createHash, randomBytes, timingSafeEqual } from 'node:crypto'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname } from 'node:path'

export interface PairedDevice {
  readonly id: string
  readonly name: string
  readonly tokenHash: string
  readonly createdAt: number
  lastSeenAt: number
}

interface PersistedAuthState {
  readonly version: 1
  readonly devices: PairedDevice[]
}

function sha256Hex(value: string): string {
  return createHash('sha256').update(value, 'utf8').digest('hex')
}

function safeEqualHex(a: string, b: string): boolean {
  const bufA = Buffer.from(a, 'utf8')
  const bufB = Buffer.from(b, 'utf8')
  if (bufA.length !== bufB.length) return false
  return timingSafeEqual(bufA, bufB)
}

export class PairingAuthStore {
  private pairToken: string
  private devices: PairedDevice[] = []

  constructor(private readonly persistPath?: string) {
    this.pairToken = randomBytes(24).toString('base64url')
    this.load()
  }

  getPairToken(): string {
    return this.pairToken
  }

  rotatePairToken(): string {
    this.pairToken = randomBytes(24).toString('base64url')
    return this.pairToken
  }

  listDevices(): readonly Omit<PairedDevice, 'tokenHash'>[] {
    return this.devices.map(({ tokenHash: _omit, ...rest }) => rest)
  }

  pairWithToken(pairToken: string, deviceName: string): { deviceId: string; token: string } | null {
    if (!pairToken || !safeEqualHex(sha256Hex(pairToken), sha256Hex(this.pairToken))) {
      return null
    }
    const token = randomBytes(32).toString('base64url')
    const deviceId = randomBytes(8).toString('hex')
    const now = Date.now()
    const cleanName = deviceName.trim().slice(0, 64) || 'Android Device'
    this.devices.push({
      id: deviceId,
      name: cleanName,
      tokenHash: sha256Hex(token),
      createdAt: now,
      lastSeenAt: now,
    })
    // Rotate pair token after successful pairing so captured QR cannot be reused silently.
    this.rotatePairToken()
    this.save()
    return { deviceId, token }
  }

  verifyAccessToken(token: string | undefined): PairedDevice | null {
    if (!token) return null
    const hash = sha256Hex(token)
    for (const device of this.devices) {
      if (safeEqualHex(device.tokenHash, hash)) {
        device.lastSeenAt = Date.now()
        return device
      }
    }
    return null
  }

  revokeDevice(deviceId: string): boolean {
    const before = this.devices.length
    this.devices = this.devices.filter(d => d.id !== deviceId)
    if (this.devices.length !== before) {
      this.save()
      return true
    }
    return false
  }

  private load(): void {
    if (!this.persistPath) return
    try {
      const raw = readFileSync(this.persistPath, 'utf8')
      const parsed = JSON.parse(raw) as Partial<PersistedAuthState>
      if (parsed.version === 1 && Array.isArray(parsed.devices)) {
        this.devices = parsed.devices.filter(
          (d): d is PairedDevice =>
            typeof d?.id === 'string'
            && typeof d?.name === 'string'
            && typeof d?.tokenHash === 'string',
        )
      }
    } catch {
      // First boot or missing file: start empty.
    }
  }

  private save(): void {
    if (!this.persistPath) return
    try {
      mkdirSync(dirname(this.persistPath), { recursive: true })
      const payload: PersistedAuthState = { version: 1, devices: this.devices }
      writeFileSync(this.persistPath, JSON.stringify(payload, null, 2), 'utf8')
    } catch {
      // Non-fatal; tokens remain valid in memory for this session.
    }
  }
}
