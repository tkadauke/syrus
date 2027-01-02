import { actionHarness } from "../actions/testing"
import { runtimeTarget } from "./runtimeActions"
import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from "vitest"
import { RuntimePanel } from "./RuntimePanel"
import type { RuntimeControlLease, RuntimeSession } from "../api/chats"

type TerminalCallbacks = {
  connected(): void
  received(data: { type: string; data?: string }): void
}

const actionCable = vi.hoisted(() => ({
  createSubscription: vi.fn((_params: { channel: string; session_id?: number }, _callbacks: TerminalCallbacks) => ({ perform: vi.fn(), unsubscribe: vi.fn() }))
}))

const xtermMock = vi.hoisted(() => ({
  open: vi.fn(),
  write: vi.fn(),
  dispose: vi.fn(),
  onData: vi.fn(),
  onResize: vi.fn(),
  loadAddon: vi.fn(),
  fit: vi.fn()
}))

vi.mock("@rails/actioncable", () => ({
  createConsumer: () => ({
    subscriptions: {
      create: actionCable.createSubscription
    }
  })
}))

vi.mock("xterm", () => ({
  Terminal: class {
    cols = 132
    element: HTMLElement | null = null
    rows = 43

    loadAddon(addon: unknown) {
      xtermMock.loadAddon(addon)
    }

    open(element: HTMLElement) {
      this.element = element
      xtermMock.open(element)
    }

    write(data: string | Uint8Array) {
      xtermMock.write(data)
      if (this.element) {
        const text = typeof data === "string" ? data : new TextDecoder().decode(data)
        this.element.append(document.createTextNode(text))
      }
    }

    onData(callback: (data: string) => void) {
      xtermMock.onData(callback)
      return { dispose: vi.fn() }
    }

    onResize(callback: (size: { cols: number; rows: number }) => void) {
      xtermMock.onResize(callback)
      return { dispose: vi.fn() }
    }

    dispose() {
      xtermMock.dispose()
    }
  }
}))

vi.mock("@xterm/addon-fit", () => ({
  FitAddon: class {
    fit() {
      xtermMock.fit()
    }
  }
}))

beforeEach(() => {
  vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockReturnValue({
    bottom: 400,
    height: 400,
    left: 0,
    right: 800,
    top: 0,
    width: 800,
    x: 0,
    y: 0,
    toJSON: () => ({})
  })
  actionCable.createSubscription.mockClear()
  xtermMock.open.mockClear()
  xtermMock.write.mockClear()
  xtermMock.dispose.mockClear()
  xtermMock.onData.mockClear()
  xtermMock.onResize.mockClear()
  xtermMock.loadAddon.mockClear()
  xtermMock.fit.mockClear()
})

afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
})

function terminalSessionFixture(overrides: Partial<RuntimeSession> = {}): RuntimeSession {
  return sessionFixture({
    provider_key: "cli_tui",
    display_name: "Terminal",
    capabilities: { input: ["keyboard", "stdin", "resize"] },
    metadata: { terminal_session_id: 404 },
    ...overrides
  })
}

function sessionFixture(overrides: Partial<RuntimeSession> = {}): RuntimeSession {
  return {
    id: 101,
    provider_key: "browser",
    display_name: "Browser",
    state: "running",
    primary: true,
    workspace_ref: "/workspaces/26148",
    capabilities: {},
    metadata: { port: 3001, url: "http://127.0.0.1:3001" },
    stream_url: null,
    latest_frame_url: null,
    latest_frame_at: null,
    last_error: null,
    active_agent_input_lease: null,
    ...overrides
  }
}

function agentLease(overrides: Partial<RuntimeControlLease> = {}): RuntimeControlLease {
  return {
    id: 5,
    owner: "agent",
    owner_ref: "coding_mode_chat:8",
    mode: "input",
    reason: "typing",
    state: "active",
    acquired_at: "2026-01-01T00:00:00Z",
    expires_at: "2026-01-01T00:00:30Z",
    cancellable: true,
    ...overrides
  }
}

function versionedFrameUrl(capturedAt: string) {
  return `/api/v1/app/chats/8/runtime_sessions/101/frame?latest_frame_at=${encodeURIComponent(capturedAt)}`
}

function renderPanel(client = new QueryClient({ defaultOptions: { queries: { retry: false } } })) {
  render(
    <QueryClientProvider client={client}>
      <RuntimePanel chatId={8} />
    </QueryClientProvider>
  )
  return client
}

function mockFetch(handler: (url: string, method: string) => Response | Promise<Response>) {
  vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = typeof input === "string" ? input : input.toString()
    const method = (init?.method || "GET").toUpperCase()
    return Promise.resolve(handler(url, method))
  })
}

describe("RuntimePanel empty/loading/error states", () => {
  it("shows the empty state when there are no runtime sessions", async () => {
    mockFetch(() => jsonResponse({ runtime_sessions: [] }))

    renderPanel()

    expect(await screen.findByText("No runtime sessions yet.")).toBeInTheDocument()
  })

  it("shows an error message when the sessions request fails", async () => {
    mockFetch(() => jsonResponse({ error: { code: "server_error", message: "boom" } }, 500))

    renderPanel()

    expect(await screen.findByText("Could not load runtime sessions.")).toBeInTheDocument()
  })
})

describe("RuntimePanel session detail", () => {
  it("renders the session state, provider metadata, and empty logs", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({ runtime_sessions: [sessionFixture()] })
    })

    renderPanel()

    expect(await screen.findByText("Browser")).toBeInTheDocument()
    expect(screen.getByText("running")).toBeInTheDocument()
    expect(screen.getByText("browser")).toBeInTheDocument()
    expect(screen.getByText("/workspaces/26148")).toBeInTheDocument()
    expect(screen.getByText("No log output yet.")).toBeInTheDocument()
    expect(screen.getByText("No screenshot captured yet.")).toBeInTheDocument()
  })

  it("shows the latest screenshot when latest_frame_url is present", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [sessionFixture({ latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame", latest_frame_at: "2026-01-01T00:00:00Z" })]
      })
    })

    renderPanel()

    const image = await screen.findByAltText("Latest screenshot")
    expect(image).toHaveAttribute("src", versionedFrameUrl("2026-01-01T00:00:00Z"))
  })

  it("renders a provider-neutral live visual frame for screenshot-stream sessions", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            capabilities: { stream: "screenshot" },
            stream_url: "/api/v1/app/chats/8/runtime_sessions/101/stream"
          })
        ]
      })
    })

    renderPanel()

    const image = await screen.findByAltText("Latest screenshot")
    expect(image).toHaveAttribute("src", "/api/v1/app/chats/8/runtime_sessions/101/stream")
    expect(screen.getByText("Refreshing live frame...")).toBeInTheDocument()

    fireEvent.load(image)
    expect(await screen.findByText("Live frame")).toBeInTheDocument()
  })

  it("renders an mjpeg live stream as an image with no extra frontend wiring", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            capabilities: { stream: "mjpeg" },
            stream_url: "/api/v1/app/chats/8/runtime_sessions/101/stream"
          })
        ]
      })
    })

    renderPanel()

    const image = await screen.findByAltText("Latest screenshot")
    expect(image).toHaveAttribute("src", "/api/v1/app/chats/8/runtime_sessions/101/stream")
  })

  it("fits a portrait iOS simulator stream inside the frame instead of clipping or stretching it", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            provider_key: "ios_simulator",
            display_name: "iOS Simulator",
            capabilities: { stream: "mjpeg", input: ["tap", "swipe"] },
            stream_url: "/api/v1/app/chats/8/runtime_sessions/101/stream",
            metadata: { video: { state: "live", fps: 10 } }
          })
        ]
      })
    })

    renderPanel()

    const image = await screen.findByAltText("Latest screenshot")
    expect(image).toHaveAttribute("src", "/api/v1/app/chats/8/runtime_sessions/101/stream")
    // object-contain letterboxes any aspect ratio (portrait phone, rotated landscape) within the width and max height.
    expect(image).toHaveClass("object-contain", "w-full", "max-h-64")
  })

  it("falls back to the latest captured frame when a visual stream fails", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            capabilities: { stream: "screenshot" },
            stream_url: "/api/v1/app/chats/8/runtime_sessions/101/stream",
            latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
            latest_frame_at: "2026-01-01T00:00:00Z"
          })
        ]
      })
    })

    renderPanel()

    const image = await screen.findByAltText("Latest screenshot")
    expect(image).toHaveAttribute("src", "/api/v1/app/chats/8/runtime_sessions/101/stream")
    fireEvent.error(image)

    await waitFor(() => {
      expect(screen.getByAltText("Latest screenshot")).toHaveAttribute("src", versionedFrameUrl("2026-01-01T00:00:00Z"))
    })
    expect(screen.getByText(/Live frame unavailable; showing latest capture/)).toBeInTheDocument()
  })

  it("marks latest-frame fallback stale when an active visual session stops refreshing", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date("2026-01-01T00:01:00Z"))

    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            capabilities: { stream: "screenshot" },
            latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
            latest_frame_at: "2026-01-01T00:00:00Z"
          })
        ]
      })
    })

    renderPanel()

    expect(await screen.findByText(/Latest capture may be stale/)).toBeInTheDocument()
  })

  it("shows visual runtime failures without hiding the latest frame fallback", async () => {
    mockFetch((url) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            state: "failed",
            capabilities: { stream: "screenshot" },
            latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
            latest_frame_at: "2026-01-01T00:00:00Z",
            last_error: "browser died"
          })
        ]
      })
    })

    renderPanel()

    expect(await screen.findByAltText("Latest screenshot")).toHaveAttribute("src", versionedFrameUrl("2026-01-01T00:00:00Z"))
    expect(screen.getByText("Runtime disconnected or failed.")).toBeInTheDocument()
  })

  it("polls and appends new log lines using the returned cursor", async () => {
    let logCalls = 0
    mockFetch((url) => {
      if (url.includes("/logs")) {
        logCalls += 1
        const cursor = new URL(url, "http://localhost").searchParams.get("cursor")
        if (cursor === "0" || cursor === null) return jsonResponse({ entries: ["line-1"], cursor: 1 })
        return jsonResponse({ entries: [], cursor: 1 })
      }
      return jsonResponse({ runtime_sessions: [sessionFixture()] })
    })

    renderPanel()

    expect(await screen.findByText("line-1")).toBeInTheDocument()
    expect(logCalls).toBeGreaterThan(0)
  })
})

describe("RuntimePanel capture action", () => {
  it("captures a screenshot, refreshes the session in place, and invalidates chat media", async () => {
    mockFetch((url, method) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      if (url.includes("/capture") && method === "POST") {
        return jsonResponse({
          runtime_session: sessionFixture({ latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame", latest_frame_at: "2026-01-01T00:05:00Z" })
        })
      }
      return jsonResponse({ runtime_sessions: [sessionFixture()] })
    })

    const client = renderPanel()
    client.setQueryData(["chat_media", "8"], { media: [] })

    await screen.findByText("No screenshot captured yet.")
    fireEvent.click(screen.getByRole("button", { name: "Capture" }))

    expect(await screen.findByAltText("Latest screenshot")).toBeInTheDocument()
    await waitFor(() => expect(client.getQueryState(["chat_media", "8"])?.isInvalidated).toBe(true))
  })

  it("refreshes stable latest-frame URLs when capture advances latest_frame_at", async () => {
    mockFetch((url, method) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      if (url.includes("/capture") && method === "POST") {
        return jsonResponse({
          runtime_session: sessionFixture({
            latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
            latest_frame_at: "2026-01-01T00:05:00Z"
          })
        })
      }
      return jsonResponse({
        runtime_sessions: [
          sessionFixture({
            latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
            latest_frame_at: "2026-01-01T00:00:00Z"
          })
        ]
      })
    })

    renderPanel()

    expect(await screen.findByAltText("Latest screenshot")).toHaveAttribute("src", versionedFrameUrl("2026-01-01T00:00:00Z"))
    fireEvent.click(screen.getByRole("button", { name: "Capture" }))

    await waitFor(() => {
      expect(screen.getByAltText("Latest screenshot")).toHaveAttribute("src", versionedFrameUrl("2026-01-01T00:05:00Z"))
    })
  })
})

describe("RuntimePanel visual input", () => {
  function operatorLeaseFixture(overrides: Partial<RuntimeControlLease> = {}): RuntimeControlLease {
    return {
      id: 9,
      owner: "user",
      owner_ref: "operator:1",
      mode: "input",
      reason: "Operator took control from the Runtime panel.",
      state: "active",
      acquired_at: "2026-01-01T00:00:00.000Z",
      expires_at: "2099-01-01T00:01:00.000Z",
      cancellable: true,
      ...overrides
    }
  }

  it("does not send pointer input until the operator takes control", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      const method = (init?.method || "GET").toUpperCase()
      if (url.includes("/logs")) return Promise.resolve(jsonResponse({ entries: [], cursor: 0 }))
      if (url.includes("/input") && method === "POST") return Promise.resolve(jsonResponse({ runtime_session: sessionFixture(), result: { delivered: true } }))
      return Promise.resolve(
        jsonResponse({
          runtime_sessions: [
            sessionFixture({
              capabilities: { stream: "screenshot", input: ["pointer", "keyboard"] },
              latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
              latest_frame_at: "2026-01-01T00:00:00Z"
            })
          ]
        })
      )
    })

    renderPanel()

    const surface = await screen.findByLabelText("Runtime visual input surface")
    fireEvent.pointerUp(surface, { clientX: 100, clientY: 120, button: 0, pointerType: "mouse" })

    expect(fetchSpy.mock.calls.some(([input]) => String(input).includes("/input"))).toBe(false)
  })

  it("sends provider-neutral pointer, keyboard, and text input after control is taken", async () => {
    const inputPayloads: unknown[] = []
    vi.spyOn(HTMLImageElement.prototype, "getBoundingClientRect").mockReturnValue({
      bottom: 220,
      height: 200,
      left: 50,
      right: 450,
      top: 20,
      width: 400,
      x: 50,
      y: 20,
      toJSON: () => ({})
    })
    const visualSession = sessionFixture({
      capabilities: { stream: "screenshot", input: ["pointer", "keyboard"] },
      latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
      latest_frame_at: "2026-01-01T00:00:00Z"
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      const method = (init?.method || "GET").toUpperCase()
      if (url.includes("/logs")) return Promise.resolve(jsonResponse({ entries: [], cursor: 0 }))
      if (url.includes("/take_control") && method === "POST") {
        return Promise.resolve(jsonResponse({ runtime_session: visualSession, lease: operatorLeaseFixture() }))
      }
      if (url.includes("/input") && method === "POST") {
        inputPayloads.push(JSON.parse(String(init?.body)).event)
        return Promise.resolve(jsonResponse({ runtime_session: visualSession, result: { delivered: true } }))
      }
      return Promise.resolve(jsonResponse({ runtime_sessions: [visualSession] }))
    })

    renderPanel()

    fireEvent.click(await screen.findByRole("button", { name: "Take Control" }))
    expect(await screen.findByText("You (input)")).toBeInTheDocument()

    const surface = screen.getByLabelText("Runtime visual input surface")
    fireEvent.pointerUp(surface, { clientX: 250, clientY: 120, button: 0, pointerType: "mouse" })
    fireEvent.keyDown(surface, { key: "Enter", code: "Enter" })
    fireEvent.paste(surface, { clipboardData: { getData: () => "hello" } })

    await waitFor(() => {
      expect(inputPayloads).toHaveLength(3)
    })
    expect(inputPayloads[0]).toMatchObject({
      type: "pointer",
      action: "click",
      x: 200,
      y: 100,
      normalized_x: 0.5,
      normalized_y: 0.5,
      source_width: 400,
      source_height: 200,
      pointer_type: "mouse"
    })
    expect(inputPayloads[1]).toMatchObject({ type: "keyboard", action: "key_down", key: "Enter", code: "Enter" })
    expect(inputPayloads[2]).toMatchObject({ type: "text", text: "hello" })
  })

  it("hydrates an existing operator lease after the Runtime tab remounts", async () => {
    const inputPayloads: unknown[] = []
    const visualSession = sessionFixture({
      active_user_input_lease: operatorLeaseFixture(),
      capabilities: { stream: "screenshot", input: ["pointer", "keyboard"] },
      latest_frame_url: "/api/v1/app/chats/8/runtime_sessions/101/frame",
      latest_frame_at: "2026-01-01T00:00:00Z"
    })
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      const method = (init?.method || "GET").toUpperCase()
      if (url.includes("/logs")) return Promise.resolve(jsonResponse({ entries: [], cursor: 0 }))
      if (url.includes("/input") && method === "POST") {
        inputPayloads.push(JSON.parse(String(init?.body)).event)
        return Promise.resolve(jsonResponse({ runtime_session: visualSession, result: { delivered: true } }))
      }
      if (url.includes("/take_control") && method === "POST") {
        return Promise.resolve(jsonResponse({ error: { code: "validation_failed", message: "runtime session already has an active input lease" } }, 422))
      }
      return Promise.resolve(jsonResponse({ runtime_sessions: [visualSession] }))
    })

    renderPanel()

    expect(await screen.findByText("You (input)")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Release Control" })).toBeInTheDocument()

    const surface = screen.getByLabelText("Runtime visual input surface")
    fireEvent.pointerUp(surface, { clientX: 100, clientY: 120, button: 0, pointerType: "mouse" })

    await waitFor(() => {
      expect(inputPayloads).toHaveLength(1)
    })
    expect(screen.queryByRole("button", { name: "Take Control" })).not.toBeInTheDocument()
  })
})

describe("RuntimePanel terminal live view", () => {
  function terminalCallbacks() {
    return waitFor(() => {
      const channel = actionCable.createSubscription.mock.calls.find(([params]) => params.channel === "TerminalChannel" && params.session_id === 404)
      expect(channel, "Expected a terminal subscription for the live session").toBeDefined()
      return channel![1]
    })
  }

  it("subscribes terminal runtime sessions to TerminalChannel and renders live output", async () => {
    const subscription = { perform: vi.fn(), unsubscribe: vi.fn() }
    actionCable.createSubscription.mockReturnValue(subscription)
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url.includes("/logs")) return Promise.resolve(jsonResponse({ entries: ["should-not-poll"], cursor: 1 }))
      return Promise.resolve(jsonResponse({ runtime_sessions: [terminalSessionFixture()] }))
    })

    renderPanel()

    expect(await screen.findByText("Live terminal")).toBeInTheDocument()
    const mixin = await terminalCallbacks()
    expect(fetchSpy.mock.calls.some(([input]) => String(input).includes("/logs"))).toBe(false)
    mixin.connected()
    expect(subscription.perform).toHaveBeenCalledWith("receive", { type: "resize", cols: 132, rows: 43 })

    mixin.received({ type: "replay", data: btoa("history\n") })
    mixin.received({ type: "output", data: btoa("live line\n") })

    expect(await screen.findByText(/history/)).toBeInTheDocument()
    expect(screen.getByText(/live line/)).toBeInTheDocument()
    expect(xtermMock.write).toHaveBeenCalledWith(Uint8Array.from(Array.from("live line\n", (character) => character.charCodeAt(0))))
  })

  it("handles terminal relay disconnects gracefully", async () => {
    actionCable.createSubscription.mockReturnValue({ perform: vi.fn(), unsubscribe: vi.fn() })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ runtime_sessions: [terminalSessionFixture()] }))

    renderPanel()

    const mixin = await terminalCallbacks()
    act(() => mixin.received({ type: "disconnected" }))

    expect(await screen.findByText("Session ended - reload to reconnect")).toBeInTheDocument()
    expect(screen.getByText("Terminal disconnected")).toBeInTheDocument()
  })

  it("only forwards terminal keyboard input after the operator takes control", async () => {
    const subscription = { perform: vi.fn(), unsubscribe: vi.fn() }
    actionCable.createSubscription.mockReturnValue(subscription)
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      const method = (init?.method || "GET").toUpperCase()
      if (url.includes("/take_control") && method === "POST") {
        return Promise.resolve(
          jsonResponse({
            runtime_session: terminalSessionFixture(),
            lease: {
              id: 9,
              owner: "user",
              owner_ref: "operator:1",
              mode: "input",
              reason: "Operator took control from the Runtime panel.",
              state: "active",
              acquired_at: "2026-01-01T00:00:00Z",
              expires_at: "2099-01-01T00:00:00Z",
              cancellable: true
            }
          })
        )
      }
      return Promise.resolve(jsonResponse({ runtime_sessions: [terminalSessionFixture()] }))
    })

    renderPanel()

    await waitFor(() => expect(xtermMock.onData).toHaveBeenCalled())
    const onData = xtermMock.onData.mock.calls[0][0] as (data: string) => void
    onData("before\n")
    expect(subscription.perform).not.toHaveBeenCalledWith("receive", { type: "input", data: "before\n" })

    fireEvent.click(screen.getByRole("button", { name: "Take Control" }))
    expect(await screen.findByText("You (input)")).toBeInTheDocument()
    onData("after\n")

    expect(subscription.perform).toHaveBeenCalledWith("receive", { type: "input", data: "after\n" })
  })
})

describe("RuntimePanel control ownership: starting -> running -> agent takes lease -> operator aborts", () => {
  it("walks through the full control lifecycle", async () => {
    // Pin "now" to just before the mocked lease's acquired_at/expires_at
    // below -- otherwise the control-lease heartbeat (which checks the
    // real clock) sees an already-"expired" fixture lease and immediately
    // fires an unmocked renew_control request.
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date("2026-01-01T00:09:59Z"))

    let sessionCalls = 0
    mockFetch((url, method) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      if (url.includes("/take_control") && method === "POST") {
        return jsonResponse({
          runtime_session: sessionFixture({ state: "running", active_agent_input_lease: null }),
          lease: {
            id: 9,
            owner: "user",
            owner_ref: "operator:1",
            mode: "input",
            reason: "Operator took control from the Runtime panel.",
            state: "active",
            acquired_at: "2026-01-01T00:10:00Z",
            expires_at: "2026-01-01T00:10:30Z",
            cancellable: true
          }
        })
      }
      if (url.endsWith("/runtime_sessions") && method === "GET") {
        sessionCalls += 1
        if (sessionCalls === 1) {
          return jsonResponse({ runtime_sessions: [sessionFixture({ state: "starting", active_agent_input_lease: null })] })
        }
        return jsonResponse({ runtime_sessions: [sessionFixture({ state: "running", active_agent_input_lease: agentLease() })] })
      }
      return jsonResponse({})
    })

    const client = renderPanel()

    // 1. starting, no one in control yet.
    expect(await screen.findByText("starting")).toBeInTheDocument()
    expect(screen.getByText("None")).toBeInTheDocument()

    // 2. running, and the agent has acquired an input lease (simulates the
    // next poll tick without depending on real timers).
    await act(async () => {
      await client.invalidateQueries()
    })
    expect(await screen.findByText("running")).toBeInTheDocument()
    expect(await screen.findByText("Agent (input)")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Abort Agent Control" })).toBeInTheDocument()

    // 3. the operator aborts agent control and takes over.
    fireEvent.click(screen.getByRole("button", { name: "Abort Agent Control" }))

    expect(await screen.findByText("You (input)")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Release Control" })).toBeInTheDocument()
  })
})

describe("RuntimePanel control lease heartbeat", () => {
  function operatorLeaseFixture(overrides: Partial<RuntimeControlLease> = {}): RuntimeControlLease {
    return {
      id: 9,
      owner: "user",
      owner_ref: "operator:1",
      mode: "input",
      reason: "Operator took control from the Runtime panel.",
      state: "active",
      acquired_at: "2026-01-01T00:00:00.000Z",
      expires_at: "2026-01-01T00:01:00.000Z",
      cancellable: true,
      ...overrides
    }
  }

  it("renews the operator's own lease before it expires instead of letting it lapse", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date("2026-01-01T00:00:00.000Z"))

    let renewCalls = 0
    mockFetch((url, method) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      if (url.includes("/take_control") && method === "POST") {
        return jsonResponse({ runtime_session: sessionFixture(), lease: operatorLeaseFixture() })
      }
      if (url.includes("/renew_control") && method === "POST") {
        renewCalls += 1
        return jsonResponse({
          runtime_session: sessionFixture(),
          lease: operatorLeaseFixture({ expires_at: "2026-01-01T00:01:50.000Z" })
        })
      }
      if (url.endsWith("/runtime_sessions") && method === "GET") return jsonResponse({ runtime_sessions: [sessionFixture()] })
      return jsonResponse({})
    })

    renderPanel()

    expect(await screen.findByText("running")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Take Control" }))
    expect(await screen.findByText("You (input)")).toBeInTheDocument()
    expect(renewCalls).toBe(0)

    // The lease was granted for 60s; jump to just inside the renewal margin
    // (the heartbeat checks every 5s and renews once <=15s remain).
    await act(async () => {
      await vi.advanceTimersByTimeAsync(50_000)
    })

    expect(renewCalls).toBeGreaterThan(0)
    expect(screen.getByText("You (input)")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Release Control" })).toBeInTheDocument()
  })

  it("shows a lapsed-control message and reverts to None when the heartbeat can't renew in time", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date("2026-01-01T00:00:00.000Z"))

    mockFetch((url, method) => {
      if (url.includes("/logs")) return jsonResponse({ entries: [], cursor: 0 })
      if (url.includes("/take_control") && method === "POST") {
        return jsonResponse({ runtime_session: sessionFixture(), lease: operatorLeaseFixture() })
      }
      if (url.includes("/renew_control") && method === "POST") {
        return jsonResponse({ error: { code: "validation_failed", message: "lease already lapsed" } }, 422)
      }
      if (url.endsWith("/runtime_sessions") && method === "GET") return jsonResponse({ runtime_sessions: [sessionFixture()] })
      return jsonResponse({})
    })

    renderPanel()

    expect(await screen.findByText("running")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Take Control" }))
    expect(await screen.findByText("You (input)")).toBeInTheDocument()

    await act(async () => {
      await vi.advanceTimersByTimeAsync(50_000)
    })

    expect(await screen.findByText("Control lapsed before it could be renewed. Take Control again to resume.")).toBeInTheDocument()
    expect(screen.getByText("None")).toBeInTheDocument()
  })
})

it("rejects Capture frame (440) when the provider reports a failure", async () => {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const session = sessionFixture()
  mockFetch((url) => {
    if (url.endsWith("/discover")) return jsonResponse({ rows: [{ key: "capture" }] })
    if (url.endsWith("/capture")) return jsonResponse({ error: { code: "capture_failed" } }, 422)
    return jsonResponse({ runtime_sessions: [session] })
  })
  renderPanel()
  await screen.findByText("Browser")
  harness.context.publish({ focus: runtimeTarget(8, session) })
  const [capture] = await harness.client.search("Capture frame", harness.signal, "core.runtime")
  await expect(harness.client.prepare(capture)!.execute()).rejects.toMatchObject({ status: 422, code: "capture_failed" })
  expect(screen.getByText("Browser")).toBeVisible()
})

it("binds Runtime Actions 438–441 to the selected live session, updates its controls and downloads paged logs", async () => {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const { context, client } = harness
  const search = (term = "") => client.search(term, harness.signal, "core.runtime")
  let session = sessionFixture()
  const writes: string[] = []
  mockFetch((url, method) => {
    if (url.endsWith("/discover"))
      return jsonResponse({ rows: [{ key: session.active_user_input_lease ? "release_control" : "take_control" }, { key: "capture" }, { key: "logs" }] })
    if (url.includes("/logs")) return jsonResponse(url.includes("cursor=1") ? { entries: [], cursor: 1 } : { entries: ["line"], cursor: 1 })
    if (method === "POST") {
      writes.push(url)
      if (url.endsWith("/take_control"))
        session = sessionFixture({ active_user_input_lease: agentLease({ id: 8, owner: "user", owner_ref: "operator:1", expires_at: null }) })
      if (url.endsWith("/release_control")) session = sessionFixture()
      if (url.endsWith("/capture")) session = sessionFixture({ display_name: "Captured" })
      return jsonResponse({ runtime_session: session })
    }
    return jsonResponse({ runtime_sessions: [session] })
  })
  renderPanel()
  await screen.findByText("Browser")
  context.publish({ focus: runtimeTarget(8, session) })
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([438, 440, 441])
  const take = client.prepare(rows[0])!
  await take.execute()
  expect(writes).toEqual([])
  await act(async () => {
    await take.execute(true)
  })
  expect(await screen.findByRole("button", { name: "Release Control" })).toBeVisible()
  context.publish({ focus: runtimeTarget(8, session) })
  const [release] = await search()
  expect(release.inventory).toEqual([439])
  await act(async () => {
    await client.prepare(release)!.execute()
  })
  await screen.findByRole("button", { name: "Take Control" })
  context.publish({ focus: runtimeTarget(8, session) })
  const capture = (await search("Capture frame"))[0]
  await act(async () => {
    await client.prepare(capture)!.execute()
  })
  await screen.findByText("Captured")
  const download = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  const create = vi.fn(() => "blob:logs")
  vi.stubGlobal(
    "URL",
    class extends URL {
      static createObjectURL = create
      static revokeObjectURL = vi.fn()
    }
  )
  const logs = (await search("Download logs"))[0]
  await client.prepare(logs)!.execute()
  expect(download.mock.instances[0]).toMatchObject({ download: "runtime-101.log" })
  expect(writes).toEqual(["take_control", "release_control", "capture"].map((key) => "/api/v1/app/chats/8/runtime_sessions/101/" + key))
  const stale = client.prepare((await search("Take control"))[0])!
  context.publish({ focus: runtimeTarget(8, sessionFixture({ id: 202 })) })
  expect(await stale.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
})
