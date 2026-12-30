import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { PreviewBroker, durationsFor, sanitizeParams, type PreviewBrokerEffects, type PreviewBrokerState } from "./previewBroker"

const api = vi.hoisted(() => ({
  checkPreviewCapability: vi.fn(),
  grantPreviewCapability: vi.fn(),
  spendPreviewCapability: vi.fn(),
  fetchBrokeredRequest: vi.fn()
}))
vi.mock("../../api/previewCapabilities", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../api/previewCapabilities")>()),
  ...api
}))

type FakeFrame = { postMessage: ReturnType<typeof vi.fn> }

function setup() {
  const frame: FakeFrame = { postMessage: vi.fn() }
  const stranger: FakeFrame = { postMessage: vi.fn() }
  const effects: PreviewBrokerEffects = {
    openExternal: vi.fn(),
    download: vi.fn(),
    writeClipboard: vi.fn().mockResolvedValue(undefined),
    readClipboard: vi.fn().mockResolvedValue("pasted"),
    reloadFrame: vi.fn()
  }
  let state: PreviewBrokerState = { prompt: null, queued: 0, notices: [] }
  const broker = new PreviewBroker({
    getFrame: () => frame as unknown as Window,
    token: "signed-token",
    effects,
    onChange: (next) => {
      state = next
    }
  })

  // A sandboxed frame without allow-same-origin posts with origin "null".
  function post(data: unknown, { source = frame, origin = "null" }: { source?: FakeFrame | null; origin?: string } = {}) {
    broker.handleMessage({ data, source, origin } as unknown as MessageEvent)
  }
  const request = (id: string, capability: string, params: Record<string, unknown> = {}) => ({
    source: "syrus-preview",
    v: 1,
    type: "request",
    id,
    capability,
    params
  })
  const waitForPrompt = (id: string) => vi.waitFor(() => expect(state.prompt?.id).toBe(id))
  const waitForReply = (id: string) => vi.waitFor(() => expect(replies(frame)).toContainEqual(expect.objectContaining({ id })))

  return { broker, frame, stranger, effects, post, request, waitForPrompt, waitForReply, state: () => state }
}

const replies = (frame: FakeFrame) => frame.postMessage.mock.calls.map(([message]) => message)

beforeEach(() => {
  api.checkPreviewCapability.mockResolvedValue({ allowed: false })
  api.grantPreviewCapability.mockResolvedValue({ grant_id: 1 })
  api.spendPreviewCapability.mockResolvedValue({ ok: true })
  api.fetchBrokeredRequest.mockResolvedValue({ status: 200, headers: {}, body: "b2s=", url: "https://api.example.com/x" })
})
afterEach(() => vi.clearAllMocks())

describe("PreviewBroker message authentication", () => {
  it("ignores messages from any window other than the preview iframe", () => {
    const { post, request, stranger, state } = setup()

    post(request("a", "network", { url: "https://api.example.com/x" }), { source: stranger })
    post(request("b", "network", { url: "https://api.example.com/x" }), { source: null })

    expect(api.checkPreviewCapability).not.toHaveBeenCalled()
    expect(state().prompt).toBeNull()
  })

  it("ignores messages that claim a real origin, since the sandboxed frame only has the opaque one", () => {
    const { post, request, state } = setup()

    post(request("a", "network", { url: "https://api.example.com/x" }), { origin: "https://syrus.example.org" })
    post(request("b", "network", { url: "https://api.example.com/x" }), { origin: "https://preview-panel-1-0123456789abcdef.lvh.me" })

    expect(api.checkPreviewCapability).not.toHaveBeenCalled()
    expect(state().prompt).toBeNull()
  })

  it("ignores malformed envelopes and replayed request ids", async () => {
    const { post, request, waitForPrompt, state } = setup()

    post(null)
    post("string")
    post({ ...request("a", "network"), v: 2 })
    post({ ...request("a", "network"), source: "other" })
    post(request("", "network"))
    post(request("a".repeat(200), "network"))
    post(request("ok", "network", { url: "https://api.example.com/x" }))
    post(request("ok", "network", { url: "https://api.example.com/x" }))
    await waitForPrompt("ok")

    expect(api.checkPreviewCapability).toHaveBeenCalledTimes(1)
    expect(state().queued).toBe(0)
  })

  it("rejects capabilities the page may not request, such as granting itself assets", () => {
    const { post, request, frame } = setup()

    post(request("a", "external_asset", { url: "https://cdn.example.com" }))
    post(request("b", "root"))

    expect(replies(frame)).toEqual([
      { source: "syrus-preview-host", id: "a", ok: false, error: "unsupported" },
      { source: "syrus-preview-host", id: "b", ok: false, error: "unsupported" }
    ])
    expect(api.grantPreviewCapability).not.toHaveBeenCalled()
  })

  it("treats params as untrusted input", () => {
    expect(sanitizeParams({ url: 5 })).toBeNull()
    expect(sanitizeParams({ headers: { a: 1 } })).toBeNull()
    expect(sanitizeParams({ url: "https://a.test/" + "x".repeat(5000) })).toBeNull()
    expect(sanitizeParams({ blob: "not a blob" })).toBeNull()
    expect(sanitizeParams({ data_url: "javascript:alert(1)" })).toBeNull()
    expect(sanitizeParams({ filename: "../../etc/passwd" })?.filename).toBe(".._.._etc_passwd")
    expect(sanitizeParams({ unexpected: "ignored", text: "hi" })).toEqual({ text: "hi" })
  })
})

describe("PreviewBroker decisions", () => {
  it("asks before using a capability with no standing grant, then performs the brokered request once allowed", async () => {
    const { post, request, broker, waitForPrompt, waitForReply, frame, state } = setup()

    post(request("n1", "network", { url: "https://api.example.com/x?q=1", method: "post", body: "YQ==" }))
    await waitForPrompt("n1")

    expect(state().prompt).toMatchObject({
      id: "n1",
      capability: "network",
      method: "POST",
      origin: "https://api.example.com",
      durations: ["once", "session", "always"]
    })
    expect(api.fetchBrokeredRequest).not.toHaveBeenCalled()

    broker.decide("n1", "session")
    await waitForReply("n1")

    expect(api.grantPreviewCapability).toHaveBeenCalledWith(
      expect.objectContaining({ token: "signed-token", capability: "network", method: "post" }),
      "session"
    )
    expect(api.fetchBrokeredRequest).toHaveBeenCalledOnce()
    expect(replies(frame)).toEqual([{ source: "syrus-preview-host", id: "n1", ok: true, result: expect.objectContaining({ status: 200 }) }])
    expect(state().prompt).toBeNull()
  })

  it("does not prompt when a standing grant already covers the request", async () => {
    api.checkPreviewCapability.mockResolvedValue({ allowed: true })
    const { post, request, waitForReply, frame, state } = setup()

    post(request("n1", "network", { url: "https://api.example.com/x" }))
    await waitForReply("n1")

    expect(state().prompt).toBeNull()
    expect(replies(frame)[0]).toMatchObject({ id: "n1", ok: true })
  })

  it("denies without contacting the network, and stays silent about repeats of the same denied request", async () => {
    const { post, request, broker, waitForPrompt, waitForReply, frame } = setup()

    post(request("n1", "network", { url: "https://api.example.com/x", method: "GET" }))
    await waitForPrompt("n1")
    broker.decide("n1", "deny")
    post(request("n2", "network", { url: "https://api.example.com/other", method: "GET" }))
    await waitForReply("n2")

    expect(replies(frame).map((message) => [message.id, message.error])).toEqual([
      ["n1", "denied"],
      ["n2", "denied"]
    ])
    expect(api.grantPreviewCapability).not.toHaveBeenCalled()
    expect(api.fetchBrokeredRequest).not.toHaveBeenCalled()
  })

  it("ignores decisions for prompts that are not the active one (stale or forged ids)", async () => {
    const { post, request, broker, waitForPrompt, state } = setup()

    post(request("n1", "network", { url: "https://api.example.com/x" }))
    await waitForPrompt("n1")
    broker.decide("someone-else", "always")
    broker.decide("n1", "forever" as never)

    expect(api.grantPreviewCapability).not.toHaveBeenCalled()
    expect(state().prompt?.id).toBe("n1")
  })

  it("queues requests so only one prompt is ever shown, and caps the queue", async () => {
    const { post, request, state, frame } = setup()

    for (let index = 0; index < 14; index += 1) post(request(`r${index}`, "network", { url: `https://api${index}.example.com/x` }))
    await vi.waitFor(() => expect(state().queued).toBe(9))

    expect(state().prompt?.id).toBe("r0")
    expect(replies(frame).filter((message) => message.error === "too_many_requests").length).toBeGreaterThan(0)
  })

  it("offers device capabilities only session/always and reloads the frame once granted", async () => {
    const { post, request, broker, waitForPrompt, waitForReply, effects, frame, state } = setup()

    post(request("c1", "camera"))
    await waitForPrompt("c1")
    expect(state().prompt?.durations).toEqual(["session", "always"])
    expect(durationsFor("geolocation")).toEqual(["session", "always"])

    broker.decide("c1", "once")
    expect(api.grantPreviewCapability).not.toHaveBeenCalled()

    broker.decide("c1", "session")
    await waitForReply("c1")
    expect(effects.reloadFrame).toHaveBeenCalledOnce()
    expect(replies(frame)[0]).toMatchObject({ id: "c1", ok: false, error: "reload" })
  })

  it("spends the grant before navigating, downloading or touching the clipboard", async () => {
    const { post, request, broker, waitForPrompt, waitForReply, effects, frame } = setup()

    let allowUse!: () => void
    const grant = new Promise<void>((resolve) => {
      allowUse = resolve
    })
    api.spendPreviewCapability.mockReturnValueOnce(grant)
    post(request("nav", "navigate", { url: "https://example.com/docs" }))
    await waitForPrompt("nav")
    broker.decide("nav", "once")
    await vi.waitFor(() =>
      expect(api.spendPreviewCapability).toHaveBeenCalledWith(expect.objectContaining({ capability: "navigate", url: "https://example.com/docs" }))
    )
    expect(effects.openExternal).not.toHaveBeenCalled()
    allowUse()
    await waitForReply("nav")
    post(request("clip", "clipboard_read"))
    await waitForPrompt("clip")
    broker.decide("clip", "once")
    await waitForReply("clip")

    expect(effects.openExternal).toHaveBeenCalledWith("https://example.com/docs")
    expect(api.spendPreviewCapability).toHaveBeenCalledWith(expect.objectContaining({ capability: "clipboard_read" }))
    expect(replies(frame)).toContainEqual(expect.objectContaining({ id: "clip", ok: true, result: { text: "pasted" } }))
  })

  it("never performs the action when the server refuses the grant or the use", async () => {
    api.spendPreviewCapability.mockRejectedValue(Object.assign(new Error("nope"), { code: "not_granted" }))
    const { post, request, broker, waitForPrompt, waitForReply, effects, frame } = setup()

    post(request("nav", "navigate", { url: "https://example.com/docs" }))
    await waitForPrompt("nav")
    broker.decide("nav", "once")
    await waitForReply("nav")

    expect(effects.openExternal).not.toHaveBeenCalled()
    expect(replies(frame)[0]).toMatchObject({ id: "nav", ok: false, error: "not_granted" })
  })
})

describe("PreviewBroker teardown", () => {
  it("drops the prompt and every late answer when the iframe goes away", async () => {
    let finishFetch: (value: unknown) => void = () => undefined
    api.checkPreviewCapability.mockImplementation(async ({ capability }: { capability: string }) => ({ allowed: capability === "network" }))
    const pendingFetch = new Promise((resolve) => (finishFetch = resolve))
    api.fetchBrokeredRequest.mockReturnValue(pendingFetch)
    const { post, request, broker, waitForPrompt, frame, state } = setup()

    post(request("slow", "network", { url: "https://api.example.com/x" }))
    post(request("prompted", "navigate", { url: "https://example.com/" }))
    await waitForPrompt("prompted")
    await vi.waitFor(() => expect(api.fetchBrokeredRequest).toHaveBeenCalled())
    broker.destroy()
    finishFetch({ status: 200, headers: {}, body: "", url: "x" })
    await pendingFetch

    expect(frame.postMessage).not.toHaveBeenCalled()
    expect(state()).toEqual({ prompt: null, queued: 0, notices: [] })
  })

  it("stops listening after destroy, so a late message cannot reopen a prompt", () => {
    const { post, request, broker, state } = setup()
    broker.destroy()

    post(request("late", "network", { url: "https://api.example.com/x" }))

    expect(api.checkPreviewCapability).not.toHaveBeenCalled()
    expect(state().prompt).toBeNull()
  })
})

describe("blocked external assets", () => {
  const notice = (origin: unknown) => ({ source: "syrus-preview", v: 1, type: "blocked_resource", params: { origin, directive: "img-src" } })

  it("surfaces a trusted notice for a valid origin, once, and rejects anything that is not a plain origin", () => {
    const { post, state } = setup()

    post(notice("https://cdn.example.com"))
    post(notice("https://cdn.example.com"))
    post(notice("https://a.com; script-src *"))
    post(notice("javascript:alert(1)"))
    post(notice(42))

    expect(state().notices).toEqual([{ origin: "https://cdn.example.com", directive: "img-src" }])
  })

  it("grants the origin and reloads, but only for an origin it actually announced", async () => {
    const { post, broker, effects } = setup()

    await broker.allowAsset("https://never-announced.example.com", "session")
    expect(api.grantPreviewCapability).not.toHaveBeenCalled()

    post(notice("https://cdn.example.com"))
    await broker.allowAsset("https://cdn.example.com", "always")

    expect(api.grantPreviewCapability).toHaveBeenCalledWith({ token: "signed-token", capability: "external_asset", url: "https://cdn.example.com" }, "always")
    expect(effects.reloadFrame).toHaveBeenCalledOnce()
  })

  it("ignores notices from another window", () => {
    const { post, stranger, state } = setup()

    post(notice("https://cdn.example.com"), { source: stranger })

    expect(state().notices).toEqual([])
  })
})

describe("supportsBrokeredNavigation", () => {
  it("requires the Navigation API so interactive previews fail closed without it", async () => {
    const { supportsBrokeredNavigation } = await import("./usePreviewBroker")
    expect(supportsBrokeredNavigation({})).toBe(false)
    expect(supportsBrokeredNavigation({ navigation: null })).toBe(false)
    expect(supportsBrokeredNavigation({ navigation: {} })).toBe(false)
    expect(supportsBrokeredNavigation({ navigation: { addEventListener: () => {} } })).toBe(false)
    expect(supportsBrokeredNavigation({ navigation: { addEventListener: () => {}, removeEventListener: () => {} } })).toBe(true)
  })
})
