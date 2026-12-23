import {
  checkPreviewCapability,
  fetchBrokeredRequest,
  grantPreviewCapability,
  spendPreviewCapability,
  type PreviewCapabilityKind,
  type PreviewCapabilityTarget,
  type PreviewGrantDuration
} from "../../api/previewCapabilities"

// The chrome side of the preview capability broker. It is plain TypeScript
// (no React) so its security properties can be tested directly:
//
//  * A message is only considered if it came from the preview iframe's own
//    window (`event.source`, which a page cannot forge) and carries the opaque
//    "null" origin a sandboxed frame without allow-same-origin always has.
//  * The page can only *ask*. What is allowed is decided by the user through
//    UI that lives outside the iframe, and enforced by the server.
//  * Requests are bound to the frame instance that made them: tearing the frame
//    down (or reloading it with a new token) cancels everything in flight.

export const REQUESTABLE_CAPABILITIES: readonly PreviewCapabilityKind[] = [
  "network",
  "form_submit",
  "navigate",
  "download",
  "clipboard_read",
  "clipboard_write",
  "camera",
  "microphone",
  "geolocation"
]

export const DEVICE_CAPABILITIES: readonly PreviewCapabilityKind[] = ["camera", "microphone", "geolocation"]

// Device access is a property of the frame's Permissions-Policy, which only a
// reload can change, so a one-shot grant would have nothing to be spent on.
export function durationsFor(kind: PreviewCapabilityKind | "external_asset"): PreviewGrantDuration[] {
  return DEVICE_CAPABILITIES.includes(kind as PreviewCapabilityKind) || kind === "external_asset" ? ["session", "always"] : ["once", "session", "always"]
}

const MAX_QUEUE = 10
const MAX_SEEN_IDS = 500
const MAX_NOTICES = 8
const MAX_BLOB_BYTES = 25 * 1024 * 1024
const ORIGIN_PATTERN = /^https?:\/\/[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:\d{1,5})?$/i

export type PreviewRequestParams = {
  url?: string
  method?: string
  headers?: Record<string, string>
  body?: string | null
  text?: string
  filename?: string
  blob?: Blob
  dataUrl?: string
}

export type PreviewPrompt = {
  id: string
  capability: PreviewCapabilityKind
  method?: string
  origin?: string
  url?: string
  durations: PreviewGrantDuration[]
}

export type PreviewAssetNotice = { origin: string; directive: string }

export type PreviewBrokerState = { prompt: PreviewPrompt | null; queued: number; notices: PreviewAssetNotice[] }

export type PreviewBrokerEffects = {
  openExternal: (url: string) => void
  download: (file: { filename: string; blob?: Blob; dataUrl?: string }) => void
  writeClipboard: (text: string) => Promise<void>
  readClipboard: () => Promise<string>
  // A grant changed what the frame itself may do (a device feature, an
  // external asset origin): remint the token and recreate the iframe.
  reloadFrame: () => void
}

type QueuedRequest = { id: string; capability: PreviewCapabilityKind; params: PreviewRequestParams; generation: number }

export class PreviewBroker {
  private state: PreviewBrokerState = { prompt: null, queued: 0, notices: [] }
  private queue: QueuedRequest[] = []
  private active: QueuedRequest | null = null
  private seen = new Set<string>()
  private denied = new Set<string>()
  // Requests accepted and not yet answered, whether still being checked,
  // queued or showing: the cap has to count all of them.
  private outstanding = new Set<string>()
  private generation = 0
  private destroyed = false

  constructor(
    private readonly options: {
      getFrame: () => Window | null
      token: string
      effects: PreviewBrokerEffects
      onChange: (state: PreviewBrokerState) => void
    }
  ) {}

  getState() {
    return this.state
  }

  // Cancels everything still in flight. Called when the iframe goes away or is
  // recreated: late answers are dropped instead of being sent to a new page.
  destroy() {
    this.destroyed = true
    this.generation += 1
    this.queue = []
    this.active = null
    this.outstanding.clear()
    this.state = { prompt: null, queued: 0, notices: [] }
    this.options.onChange(this.state)
  }

  handleMessage = (event: MessageEvent) => {
    if (this.destroyed) return
    const frame = this.options.getFrame()
    // `source` identifies the exact window; "null" is the only origin a
    // sandboxed (opaque-origin) frame can have. A message that fails either
    // check -- another frame, the parent itself, a popup -- is not ours.
    if (!frame || event.source !== frame || event.origin !== "null") return
    const message = event.data as Record<string, unknown> | null
    if (!message || typeof message !== "object" || message.source !== "syrus-preview" || message.v !== 1) return

    if (message.type === "blocked_resource") return this.noteBlockedResource(message.params)
    if (message.type !== "request") return

    const id = typeof message.id === "string" && message.id.length > 0 && message.id.length <= 128 ? message.id : null
    if (!id || this.seen.has(id)) return // replayed or malformed
    this.remember(id)

    const capability = message.capability as PreviewCapabilityKind
    if (!REQUESTABLE_CAPABILITIES.includes(capability)) return this.reply(id, { ok: false, error: "unsupported" })
    const params = sanitizeParams(message.params)
    if (!params) return this.reply(id, { ok: false, error: "invalid_request" })

    if (this.denied.has(denialKey(capability, params))) return this.reply(id, { ok: false, error: "denied" })
    if (this.outstanding.size >= MAX_QUEUE) return this.reply(id, { ok: false, error: "too_many_requests" })

    const request = { id, capability, params, generation: this.generation }
    this.outstanding.add(id)
    void this.resolveStanding(request)
  }

  // The user's decision from the prompt. Anything that is not exactly the
  // active prompt (stale, duplicate, forged id) is ignored.
  decide(promptId: string, decision: PreviewGrantDuration | "deny") {
    const request = this.active
    if (this.destroyed || !request || request.id !== promptId) return
    if (decision === "deny") {
      this.denied.add(denialKey(request.capability, request.params))
      this.reply(request.id, { ok: false, error: "denied" })
      return this.next()
    }
    if (!durationsFor(request.capability).includes(decision)) return
    void this.grantAndPerform(request, decision)
  }

  dismissNotice(origin: string) {
    this.setState({ notices: this.state.notices.filter((notice) => notice.origin !== origin) })
  }

  // Blocked external HTML/CSS assets cannot be suspended mid-load; the only
  // honest option is a scoped grant followed by a reload.
  async allowAsset(origin: string, duration: PreviewGrantDuration) {
    if (this.destroyed || !this.state.notices.some((notice) => notice.origin === origin)) return
    const generation = this.generation
    try {
      await grantPreviewCapability({ token: this.options.token, capability: "external_asset", url: origin }, duration)
    } catch {
      // handled-error-expected: A refused grant leaves the notice up; the user can retry or dismiss it.
      return
    }
    if (generation === this.generation && !this.destroyed) this.options.effects.reloadFrame()
  }

  private async resolveStanding(request: QueuedRequest) {
    let allowed = false
    try {
      allowed = (await checkPreviewCapability(target(this.options.token, request))).allowed
    } catch (error) {
      // handled-error-expected: The server's refusal is the answer; it is relayed to the page as an error code.
      return this.fail(request, error)
    }
    if (request.generation !== this.generation) return
    if (allowed) return void this.perform(request)
    this.queue.push(request)
    this.pump()
  }

  private pump() {
    if (this.active || this.queue.length === 0) return this.publish()
    this.active = this.queue.shift() ?? null
    this.publish()
  }

  private next() {
    this.active = null
    this.pump()
  }

  private async grantAndPerform(request: QueuedRequest, duration: PreviewGrantDuration) {
    try {
      await grantPreviewCapability(target(this.options.token, request), duration)
    } catch (error) {
      // handled-error-expected: A refused grant is relayed to the page as an error code, not performed.
      this.fail(request, error)
      return this.next()
    }
    if (request.generation !== this.generation) return
    this.active = null
    await this.perform(request)
    this.next()
  }

  private async perform(request: QueuedRequest) {
    const { capability, params } = request
    const effects = this.options.effects
    try {
      const reference = target(this.options.token, request)
      if (capability === "network" || capability === "form_submit") {
        const response = await fetchBrokeredRequest({ ...reference, headers: params.headers, body: params.body })
        return this.deliver(request, { ok: true, result: response })
      }
      if (DEVICE_CAPABILITIES.includes(capability)) {
        // The grant exists; the frame needs a new token to use it.
        this.deliver(request, { ok: false, error: "reload" })
        return effects.reloadFrame()
      }
      await spendPreviewCapability(reference)
      if (request.generation !== this.generation) return
      if (capability === "navigate" && params.url) effects.openExternal(params.url)
      if (capability === "download") effects.download({ filename: params.filename ?? "download", blob: params.blob, dataUrl: params.dataUrl })
      if (capability === "clipboard_write") await effects.writeClipboard(params.text ?? "")
      if (capability === "clipboard_read") return this.deliver(request, { ok: true, result: { text: await effects.readClipboard() } })
      this.deliver(request, { ok: true, result: {} })
    } catch (error) {
      // handled-error-expected: A failed brokered action is relayed to the page as an error code.
      this.fail(request, error)
    }
  }

  private fail(request: QueuedRequest, error: unknown) {
    const code = (error as { code?: string } | null)?.code ?? "failed"
    this.deliver(request, { ok: false, error: code })
  }

  private deliver(request: QueuedRequest, payload: { ok: boolean; result?: unknown; error?: string }) {
    if (request.generation !== this.generation || this.destroyed) return
    this.reply(request.id, payload)
  }

  private reply(id: string, payload: { ok: boolean; result?: unknown; error?: string }) {
    this.outstanding.delete(id)
    const frame = this.options.getFrame()
    if (!frame || this.destroyed) return
    frame.postMessage({ source: "syrus-preview-host", id, ...payload }, "*")
  }

  private noteBlockedResource(raw: unknown) {
    const params = raw as { origin?: unknown; directive?: unknown } | null
    const origin = typeof params?.origin === "string" ? params.origin : ""
    if (!ORIGIN_PATTERN.test(origin) || this.state.notices.some((notice) => notice.origin === origin)) return
    if (this.state.notices.length >= MAX_NOTICES) return
    const directive = typeof params?.directive === "string" ? params.directive.slice(0, 32) : ""
    this.setState({ notices: [...this.state.notices, { origin, directive }] })
  }

  private remember(id: string) {
    if (this.seen.size >= MAX_SEEN_IDS) this.seen.delete(this.seen.values().next().value as string)
    this.seen.add(id)
  }

  private publish() {
    const request = this.active
    this.setState({ prompt: request ? promptFor(request) : null, queued: this.queue.length })
  }

  private setState(partial: Partial<PreviewBrokerState>) {
    this.state = { ...this.state, ...partial }
    this.options.onChange(this.state)
  }
}

function target(token: string, request: QueuedRequest): PreviewCapabilityTarget {
  return { token, capability: request.capability, url: request.params.url, method: request.params.method }
}

function denialKey(capability: PreviewCapabilityKind, params: PreviewRequestParams) {
  const origin = originOf(params.url)
  return `${capability}|${(params.method ?? "").toUpperCase()}|${origin ?? ""}`
}

function originOf(url?: string) {
  try {
    return url ? new URL(url).origin : undefined
  } catch {
    // handled-error-expected: An unparsable URL simply has no origin to show or key a denial by.
    return undefined
  }
}

function promptFor(request: QueuedRequest): PreviewPrompt {
  const { capability, params } = request
  return {
    id: request.id,
    capability,
    method: params.method?.toUpperCase(),
    origin: originOf(params.url),
    url: params.url?.slice(0, 200),
    durations: durationsFor(capability)
  }
}

function isStringRecord(value: unknown): value is Record<string, string> {
  return !!value && typeof value === "object" && Object.values(value).every((entry) => typeof entry === "string")
}

// Everything the page sends is untrusted input. Reduce it to the few typed
// fields each capability understands and reject the rest.
export function sanitizeParams(raw: unknown): PreviewRequestParams | null {
  if (raw === undefined || raw === null) return {}
  if (typeof raw !== "object") return null
  const input = raw as Record<string, unknown>
  const params: PreviewRequestParams = {}
  if (input.url !== undefined) {
    if (typeof input.url !== "string" || input.url.length > 4096) return null
    params.url = input.url
  }
  if (input.method !== undefined) {
    if (typeof input.method !== "string" || input.method.length > 16) return null
    params.method = input.method
  }
  if (input.headers !== undefined && input.headers !== null) {
    if (!isStringRecord(input.headers) || Object.keys(input.headers).length > 64) return null
    params.headers = input.headers
  }
  if (input.body !== undefined && input.body !== null) {
    if (typeof input.body !== "string" || input.body.length > 2_000_000) return null
    params.body = input.body
  }
  if (input.text !== undefined) {
    if (typeof input.text !== "string" || input.text.length > 1_000_000) return null
    params.text = input.text
  }
  if (input.filename !== undefined) {
    if (typeof input.filename !== "string") return null
    params.filename = input.filename.replace(/[\\/\0]/g, "_").slice(0, 200) || "download"
  }
  if (input.blob !== undefined) {
    if (!(input.blob instanceof Blob) || input.blob.size > MAX_BLOB_BYTES) return null
    params.blob = input.blob
  }
  if (input.data_url !== undefined) {
    if (typeof input.data_url !== "string" || !input.data_url.startsWith("data:") || input.data_url.length > 10_000_000) return null
    params.dataUrl = input.data_url
  }
  return params
}
