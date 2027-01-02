import "@app/builtInPluginContributions"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { ActionClient } from "@app/actions/client"
import type { ActionContext } from "@app/actions/context"
import { jsonResponse } from "@app/testSupport"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from "vitest"
import { MemoryRouter, useLocation } from "react-router-dom"
import type { ReactElement } from "react"
import { AppChromeV2 } from "@app/routes/AppChromeV2"
import { TerminalPane, TerminalRoute } from "./Terminal"
import type { BootstrapPayload } from "@app/api/bootstrap"
import type { TerminalSessionRecord, TerminalSessionsPayload, TerminalWorkspacesPayload } from "../api/terminal"
import i18n from "@app/i18n"

const actionCable = vi.hoisted(() => {
  const createSubscription = vi.fn(() => ({ perform: vi.fn(), unsubscribe: vi.fn() }))
  const createConsumer = vi.fn(() => ({
    subscriptions: {
      create: createSubscription
    }
  }))
  return { createConsumer, createSubscription }
})

const xtermMock = vi.hoisted(() => ({
  clear: vi.fn(),
  select: vi.fn(),
  terminalConstructor: vi.fn(),
  open: vi.fn(),
  write: vi.fn(),
  dispose: vi.fn(),
  onData: vi.fn(),
  onResize: vi.fn(),
  loadAddon: vi.fn(),
  fit: vi.fn()
}))

vi.mock("@rails/actioncable", () => ({
  createConsumer: actionCable.createConsumer
}))

vi.mock("xterm", () => ({
  Terminal: class {
    clear = xtermMock.clear
    select = xtermMock.select
    scrollToLine = vi.fn()
    getSelection = () => "selected output"
    hasSelection = () => true
    buffer = { active: { length: 1, getLine: () => ({ length: 6, getCell: (index: number) => ({ getChars: () => "a test"[index], getWidth: () => 1 }) }) } }
    cols = 132
    element: HTMLElement | null = null
    rows = 43

    constructor(options: unknown) {
      xtermMock.terminalConstructor(options)
    }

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

function Location() {
  const location = useLocation()
  return <output>{location.pathname + location.search}</output>
}

describe("TerminalRoute", () => {
  let rectSpy: ReturnType<typeof vi.spyOn> | undefined

  afterEach(async () => {
    rectSpy?.mockRestore()
    await i18n.changeLanguage("en")
  })

  beforeEach(() => {
    rectSpy = vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockReturnValue({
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
    actionCable.createConsumer.mockClear()
    xtermMock.terminalConstructor.mockClear()
    xtermMock.open.mockClear()
    xtermMock.write.mockClear()
    xtermMock.dispose.mockClear()
    xtermMock.onData.mockClear()
    xtermMock.onResize.mockClear()
    xtermMock.loadAddon.mockClear()
    xtermMock.fit.mockClear()
  })

  it("runs Terminal Actions on the focused pane without opening a shell or intercepting input", async () => {
    const sessions = terminalSessionsPayload().sessions.map((item) => ({ ...item, revision: "v1" }))
    const writes: string[] = []
    const keys = ["create", "terminate", "remove", "split", "copy", "clear", "find", "rename"]
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = String(input)
      if (url.endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key })) })
      if (url.endsWith("/lookup")) return jsonResponse({ rows: [{ type: "terminal", id: "9", revision: "old", label: "Ended" }] })
      if (init?.method === "POST") {
        writes.push(url)
        if (url.endsWith("/rename")) sessions[0].name = JSON.parse(String(init.body)).name
        return jsonResponse({ ok: true })
      }
      return jsonResponse({ ...terminalSessionsPayload(), sessions })
    })
    const clipboard = vi.fn()
    Object.defineProperty(navigator, "clipboard", { value: { writeText: clipboard }, configurable: true })
    onTestFinished(() => {
      Reflect.deleteProperty(navigator, "clipboard")
    })
    let store!: ActionContext
    function Surface() {
      store = useActionContext()!
      return <TerminalRoute />
    }
    const bootstrap = bootstrapPayload()
    const { queryClient } = renderWithClient(
      <MemoryRouter initialEntries={["/terminal?session=1"]}>
        <ActionScope bootstrap={{ ...bootstrap, app: { enabled_plugins: ["terminal"] } }}>
          <Surface />
        </ActionScope>
      </MemoryRouter>,
      bootstrap
    )
    await waitFor(() => expect(xtermMock.open).toHaveBeenCalled())
    const client = new ActionClient(store)
    onTestFinished(() => client.dispose())
    const signal = new AbortController().signal
    const search = async () => (await client.search("", signal)).filter((row) => row.id.startsWith("terminal.sessions."))
    const rows = await search()
    expect(rows.flatMap((row) => row.inventory)).toEqual([430, 431, 432, 433, 434, 435, 436, 437])
    const prepare = async (id: number) => {
      const row = (await search()).find((item) => item.inventory.includes(id))!
      const choice = row.target === "explicit" ? (await client.lookup(row, "", signal))[0] : undefined
      return client.prepare(row, undefined, choice)!
    }
    const run = async (id: number, confirm = false) => {
      const prepared = await prepare(id)
      await act(async () => {
        await prepared.execute(confirm)
      })
    }
    await run(430)
    expect(await screen.findByRole("menuitem", { name: /Scratch on local/ })).toBeVisible()
    fireEvent.click(screen.getByRole("button", { name: "+" }))
    expect(writes).toEqual([])
    await run(434)
    expect(clipboard).toHaveBeenCalledWith("selected output")
    await run(435)
    expect(xtermMock.clear).not.toHaveBeenCalled()
    await run(435, true)
    expect(xtermMock.clear).toHaveBeenCalled()
    await run(436)
    fireEvent.change(screen.getByRole("textbox", { name: "Find in terminal" }), { target: { value: "test" } })
    fireEvent.click(screen.getByRole("button", { name: "Find in terminal" }))
    expect(xtermMock.select).toHaveBeenCalledWith(2, 0, 4)
    await run(437)
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
    expect(writes).toEqual([])
    await run(437)
    fireEvent.change(screen.getByRole("textbox"), { target: { value: "Renamed" } })
    fireEvent.click(screen.getByRole("button", { name: "Rename session" }))
    expect(await screen.findByRole("tab", { name: "Renamed" })).toBeVisible()
    await run(432, true)
    await run(433)
    const review = await prepare(431)
    fireEvent.click(screen.getByRole("button", { name: /Deploy shell · #2/ }))
    expect(await screen.findByRole("tab", { name: "Deploy shell", selected: true })).toBeVisible()
    expect(await review.execute(true)).toBeUndefined()
    await run(431, true)
    expect(writes).toEqual(["/api/v1/app/terminal_sessions/1/rename", "/api/v1/app/terminal_sessions/9/remove", "/api/v1/app/terminal_sessions/2/terminate"])
    const pendingTermination = await prepare(431)
    sessions.shift()
    await act(async () => {
      await queryClient.refetchQueries({ type: "active" })
    })
    expect(await screen.findByText("This terminal session is unavailable.")).toBeVisible()
    expect(await pendingTermination.execute(true)).toBeUndefined()
    expect((await search()).flatMap((row) => row.inventory)).toEqual([430, 432])
    const stale = await prepare(430)
    store.update({ ...store.snapshot(), plugins: [] })
    expect(await stale.execute(true)).toBeUndefined()
    expect(await search()).toEqual([])
  })

  it("renders session tabs and activates the session from the URL", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(terminalSessionsPayload()))

    renderTerminalRoute("/terminal?session=2")

    await screen.findByRole("tab", { name: "Deploy shell" })
    const tablist = screen.getByRole("tablist", { name: "Terminal sessions" })
    expect(within(tablist).getByRole("tab", { name: "Deploy shell" })).toHaveAttribute("aria-selected", "true")
    expect(within(tablist).getByRole("tab", { name: "Scratch" })).toBeInTheDocument()
    expect(screen.getByText("/syrus-home/.syrus/workflows/99")).toBeInTheDocument()
  })

  it("opens the bookmarked session through the app shell and reloads its query URL", async () => {
    mockFetchBody(terminalSessionsPayload())
    const view = renderWithClient(
      <MemoryRouter initialEntries={["/app-shell/terminal/sessions/2"]}>
        <Location />
        <TerminalRoute />
      </MemoryRouter>
    )
    const bookmark = "/app-shell/terminal?session=2"
    await screen.findByText(bookmark)
    await screen.findByRole("tab", { selected: true, name: "Deploy shell" })
    await waitFor(() => expect(actionCable.createSubscription).toHaveBeenCalledWith(expect.objectContaining({ session_id: 2 }), expect.anything()))
    view.unmount()
    actionCable.createSubscription.mockClear()
    renderTerminalRoute(bookmark)
    await screen.findByRole("tab", { selected: true, name: "Deploy shell" })
    await waitFor(() => expect(actionCable.createSubscription).toHaveBeenCalledWith(expect.objectContaining({ session_id: 2 }), expect.anything()))
    expect(actionCable.createSubscription).not.toHaveBeenCalledWith(expect.objectContaining({ session_id: 1 }), expect.anything())
  })

  it("matches an existing session using the router's case and trailing slash rules", async () => {
    mockFetchBody(terminalSessionsPayload())
    renderTerminalRoute("/terminal/Sessions/2//")
    await screen.findByRole("tab", { selected: true, name: "Deploy shell" })
    await waitFor(() => expect(actionCable.createSubscription).toHaveBeenCalledWith(expect.objectContaining({ session_id: 2 }), expect.anything()))
    expect(actionCable.createSubscription).not.toHaveBeenCalledWith(expect.objectContaining({ session_id: 1 }), expect.anything())
  })

  it.each([
    "/terminal?session=99",
    "/terminal?session=",
    "/terminal?session=bad",
    "/terminal?session=1&session=2",
    "/terminal?session=1e0",
    "/terminal/Sessions/99",
    "/terminal/sessions/99//",
    "/app-shell/terminal/sessions/",
    "/terminal/sessions/2/extra"
  ])("keeps an unavailable explicit session disconnected at %s", async (url) => {
    const requests = mockFetchBody(terminalSessionsPayload())
    renderTerminalRoute(url)
    await screen.findByRole("tab", { name: "Scratch", selected: false })
    await screen.findByText("This terminal session is unavailable.")
    expect(screen.queryByRole("tab", { selected: true })).toBeNull()
    expect(actionCable.createSubscription).not.toHaveBeenCalled()
    for (const [path, options] of requests.mock.calls) {
      expect(String(path)).toBe("/api/v1/app/terminal_sessions")
      expect(options?.method ?? "GET").toBe("GET")
    }
  })

  it("ignores stale cached sessions and disconnects when a refresh removes access", async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const key = ["terminal_sessions"]
    client.setQueryData(key, terminalSessionsPayload())
    const remaining = { sessions: [terminalSession()] }
    const requests = mockFetchBody(remaining)
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/terminal?session=2"]}>
          <TerminalRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await screen.findByText("This terminal session is unavailable.")
    expect(actionCable.createSubscription).not.toHaveBeenCalled()
    const unsubscribe = vi.fn()
    actionCable.createSubscription.mockReturnValueOnce({ perform: vi.fn(), unsubscribe })
    requests.mockResolvedValueOnce(jsonResponse(terminalSessionsPayload()))
    await client.invalidateQueries({ queryKey: key })
    await screen.findByRole("tab", { selected: true, name: "Deploy shell" })
    await waitFor(() => expect(actionCable.createSubscription).toHaveBeenCalledWith(expect.objectContaining({ session_id: 2 }), expect.anything()))
    await client.invalidateQueries({ queryKey: key })
    await screen.findByText("This terminal session is unavailable.")
    expect(unsubscribe).toHaveBeenCalled()
    expect(screen.queryByRole("tab", { selected: true })).toBeNull()
    expect(actionCable.createSubscription).not.toHaveBeenCalledWith(expect.objectContaining({ session_id: 1 }), expect.anything())
  })

  it("leaves the other tabs unselected after closing the bookmarked session", async () => {
    const requests = mockFetchBody(terminalSessionsPayload())
    renderTerminalRoute("/terminal?session=2")
    const close = await screen.findByRole("button", { name: "Close Deploy shell" })
    requests.mockResolvedValueOnce(jsonResponse({ session: terminalSession({ id: 2, outcome: "killed", finished_at: "2026-06-27T12:05:00Z" }) }))
    fireEvent.click(close)
    await screen.findByText("This terminal session is unavailable.")
    expect(screen.getByRole("tab", { name: "Scratch", selected: false })).toBeInTheDocument()
    expect(actionCable.createSubscription).not.toHaveBeenCalledWith(expect.objectContaining({ session_id: 1 }), expect.anything())
  })

  it("selects the first running session on an unqualified visit", async () => {
    mockFetchBody(terminalSessionsPayload())
    renderTerminalRoute()
    await screen.findByRole("tab", { selected: true, name: "Scratch" })
  })

  it("creates a session from the workspace picker", async () => {
    const payload = terminalSessionsPayload()
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/terminal_sessions" && init?.method === "POST") {
        const session = terminalSession({ id: 3, name: "WF-100 - Follow-up" })
        payload.sessions.unshift(session)
        return Promise.resolve(jsonResponse({ session }, 201))
      }

      return Promise.resolve(jsonResponse(payload))
    })

    renderWithClient(
      <MemoryRouter initialEntries={["/terminal"]}>
        <Location />
        <TerminalRoute />
      </MemoryRouter>,
      bootstrapPayload()
    )

    fireEvent.click(await screen.findByRole("button", { name: "+" }))
    fireEvent.click(await screen.findByRole("menuitem", { name: /WF-99 - Build terminal/ }))

    // The cached tab can appear before navigation remounts the session list.
    await screen.findByText("/terminal?session=3")
    await screen.findByRole("tab", { name: "WF-100 - Follow-up", selected: true })
    const request = fetchSpy.mock.calls.find(([url, init]) => String(url) === "/api/v1/app/terminal_sessions" && init?.method === "POST")
    expect(request).toBeDefined()
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ terminal_session: { candidate_key: "workflow:99" } })
  })

  it("does not offer session creation to non-admin users", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(terminalSessionsPayload()))

    renderTerminalRoute(
      "/terminal",
      bootstrapPayload({
        current_user: { ...bootstrapPayload().current_user!, admin: false }
      })
    )

    expect(await screen.findByRole("tab", { name: "Scratch" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "+" })).not.toBeInTheDocument()
  })

  it("loads workspace candidates from their own endpoint only once the picker opens", async () => {
    const fetchSpy = mockFetchBody(terminalSessionsPayload())

    renderTerminalRoute()
    await screen.findByRole("tab", { name: "Scratch" })
    expect(fetchSpy.mock.calls.map(([url]) => String(url))).not.toContain("/api/v1/app/terminal_sessions/workspaces")
    fireEvent.click(screen.getByRole("button", { name: "+" }))
    await screen.findByRole("menuitem", { name: /WF-99 - Build terminal/ })

    const paths = fetchSpy.mock.calls.map(([input]) => String(input))
    expect(paths).toContain("/api/v1/app/terminal_sessions/workspaces")
    expect(paths).toContain("/api/v1/app/terminal_sessions")
  })

  it("groups the default workspace picker and limits each section to three choices", async () => {
    mockFetchBody(
      terminalSessionsPayload({
        workspaces: [
          workspace({ key: "workflow:1", id: 1, label: "WF-1 - Failed checkout", section: "interesting_workflows", section_title: "Interesting workflows" }),
          workspace({ key: "workflow:2", id: 2, label: "WF-2 - Running checkout", section: "interesting_workflows", section_title: "Interesting workflows" }),
          workspace({
            key: "workflow:3",
            id: 3,
            label: "WF-3 - Approved checkout",
            section: "interesting_workflows",
            section_title: "Interesting workflows"
          }),
          workspace({
            key: "workflow:4",
            id: 4,
            label: "WF-4 - Search-only checkout",
            section: "interesting_workflows",
            section_title: "Interesting workflows",
            search_text: "needle workflow"
          }),
          workspace({
            key: "workflow:5",
            id: 5,
            label: "WF-5 - Stale succeeded checkout",
            section: "interesting_workflows",
            section_title: "Interesting workflows",
            default_visible: false,
            search_text: "stale-only workflow"
          }),
          workspace({ key: "chat:10", id: 10, label: "Chat #10 - Coding terminal", kind: "chat", section: "coding_chats", section_title: "Coding chats" }),
          workspace({
            key: "worker:alpha:storage-a",
            id: "worker:alpha:storage-a",
            label: "Scratch on alpha",
            kind: "worker",
            section: "workers",
            section_title: "Workers",
            worker_hostname: "alpha",
            worker_storage_key: "storage-a"
          })
        ]
      })
    )

    renderTerminalRoute()

    fireEvent.click(await screen.findByRole("button", { name: "+" }))

    expect(await screen.findByText("Interesting workflows")).toBeInTheDocument()
    expect(screen.getByText("Coding chats")).toBeInTheDocument()
    expect(screen.getByText("Workers")).toBeInTheDocument()
    expect(screen.getByRole("menuitem", { name: /WF-1 - Failed checkout/ })).toBeInTheDocument()
    expect(screen.getByRole("menuitem", { name: /WF-2 - Running checkout/ })).toBeInTheDocument()
    expect(screen.getByRole("menuitem", { name: /WF-3 - Approved checkout/ })).toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: /WF-4 - Search-only checkout/ })).not.toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: /WF-5 - Stale succeeded checkout/ })).not.toBeInTheDocument()
  })

  it("searches workspace candidates across hidden default entries and worker metadata", async () => {
    mockFetchBody(
      terminalSessionsPayload({
        workspaces: [
          workspace({ key: "workflow:1", id: 1, label: "WF-1 - Failed checkout", section: "interesting_workflows", section_title: "Interesting workflows" }),
          workspace({ key: "workflow:2", id: 2, label: "WF-2 - Running checkout", section: "interesting_workflows", section_title: "Interesting workflows" }),
          workspace({
            key: "workflow:3",
            id: 3,
            label: "WF-3 - Approved checkout",
            section: "interesting_workflows",
            section_title: "Interesting workflows"
          }),
          workspace({
            key: "workflow:4",
            id: 4,
            label: "WF-4 - Search-only checkout",
            section: "interesting_workflows",
            section_title: "Interesting workflows",
            search_text: "needle workflow"
          }),
          workspace({
            key: "worker:beta:storage-b",
            id: "worker:beta:storage-b",
            label: "Scratch on beta",
            kind: "worker",
            section: "workers",
            section_title: "Workers",
            worker_hostname: "beta",
            worker_storage_key: "storage-b",
            search_text: "beta storage-b"
          })
        ]
      })
    )

    renderTerminalRoute()

    fireEvent.click(await screen.findByRole("button", { name: "+" }))
    await screen.findByRole("menuitem", { name: /WF-1 - Failed checkout/ })
    fireEvent.change(screen.getByRole("searchbox", { name: "Search workspaces" }), { target: { value: "storage-b" } })

    expect(await screen.findByRole("menuitem", { name: /Scratch on beta/ })).toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: /WF-1 - Failed checkout/ })).not.toBeInTheDocument()
  })

  it.each([
    ["en", "Search workspaces", "Search workspaces, chats, workers", "No workspace matches"],
    ["de", "Workspaces suchen", "Workspaces, Chats, Worker suchen", "Keine passenden Workspaces"],
    ["la", "Spatia operis quaerere", "Spatia operis, sermones, operarios quaerere", "Nulla spatia operis congruunt"]
  ])("resolves terminal picker keys in %s", async (locale, label, placeholder, emptyCopy) => {
    await i18n.changeLanguage(locale)
    mockFetchBody(terminalSessionsPayload({ workspaces: [] }))

    renderTerminalRoute()
    fireEvent.click(await screen.findByRole("button", { name: "+" }))

    expect(screen.getByRole("searchbox", { name: label })).toHaveAttribute("placeholder", placeholder)
    expect(screen.getByText(emptyCopy)).toBeInTheDocument()
  })

  it("can find stale workflow candidates through search without showing them by default", async () => {
    mockFetchBody(
      terminalSessionsPayload({
        workspaces: [
          workspace(),
          workspace({
            key: "workflow:5",
            id: 5,
            label: "WF-5 - Stale succeeded checkout",
            section: "interesting_workflows",
            section_title: "Interesting workflows",
            default_visible: false,
            search_text: "stale-only workflow"
          })
        ]
      })
    )

    renderTerminalRoute()

    fireEvent.click(await screen.findByRole("button", { name: "+" }))
    await screen.findByRole("menuitem", { name: /WF-99 - Build terminal/ })
    expect(screen.queryByRole("menuitem", { name: /WF-5 - Stale succeeded checkout/ })).not.toBeInTheDocument()

    fireEvent.change(screen.getByRole("searchbox", { name: "Search workspaces" }), { target: { value: "stale-only" } })
    expect(await screen.findByRole("menuitem", { name: /WF-5 - Stale succeeded checkout/ })).toBeInTheDocument()
  })

  it("kills a session from its tab close button", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/terminal_sessions/1" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse({ session: terminalSession({ id: 1, name: "Scratch", finished_at: "2026-06-27T12:05:00Z", outcome: "killed" }) }))
      }

      return Promise.resolve(jsonResponse(terminalSessionsPayload()))
    })

    renderTerminalRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Close Scratch" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/terminal_sessions/1", expect.objectContaining({ method: "DELETE" }))
    })
    await waitFor(() => {
      expect(screen.queryByRole("tab", { name: "Scratch" })).not.toBeInTheDocument()
    })
  })

  it("subscribes TerminalPane to the TerminalChannel and shows the disconnected overlay", async () => {
    const subscription = { perform: vi.fn(), unsubscribe: vi.fn() }
    actionCable.createSubscription.mockReturnValue(subscription)

    renderWithClient(
      <MemoryRouter>
        <TerminalPane session={terminalSession({ id: 4 })} />
      </MemoryRouter>
    )

    await waitFor(() => {
      expect(actionCable.createSubscription).toHaveBeenCalledWith(
        { channel: "TerminalChannel", session_id: 4 },
        expect.objectContaining({ connected: expect.any(Function), received: expect.any(Function) })
      )
    })
    const mixin = (
      actionCable.createSubscription.mock.calls[0] as unknown as [unknown, { connected(): void; received(data: { type: string; data?: string }): void }]
    )[1]
    mixin.connected()
    expect(subscription.perform).toHaveBeenCalledWith("receive", { type: "resize", cols: 132, rows: 43 })

    mixin.received({ type: "output", data: btoa("hello \xc3\xa9") })
    expect(await screen.findByText("hello é")).toBeVisible()

    const onData = xtermMock.onData.mock.calls[0][0] as (data: string) => void
    onData("ls\n")
    expect(subscription.perform).toHaveBeenCalledWith("receive", { type: "input", data: "ls\n" })

    const onResize = xtermMock.onResize.mock.calls[0][0] as (size: { cols: number; rows: number }) => void
    onResize({ cols: 120, rows: 40 })
    expect(subscription.perform).toHaveBeenCalledWith("receive", { type: "resize", cols: 120, rows: 40 })

    mixin.received({ type: "disconnected" })
    expect(await screen.findByText("Session ended - reload to reconnect")).toBeInTheDocument()
    expect(screen.getByText("○ disconnected")).toBeInTheDocument()
  })

  it("reuses the shared ActionCable consumer when TerminalPane remounts", async () => {
    const firstUnsubscribe = vi.fn()
    actionCable.createSubscription.mockReturnValueOnce({ perform: vi.fn(), unsubscribe: firstUnsubscribe })

    const { unmount } = renderWithClient(
      <MemoryRouter>
        <TerminalPane session={terminalSession({ id: 4 })} />
      </MemoryRouter>
    )

    await waitFor(() =>
      expect(actionCable.createSubscription).toHaveBeenCalledWith(
        { channel: "TerminalChannel", session_id: 4 },
        expect.objectContaining({ connected: expect.any(Function), received: expect.any(Function) })
      )
    )
    const consumerCreationsAfterFirstMount = actionCable.createConsumer.mock.calls.length
    expect(consumerCreationsAfterFirstMount).toBeLessThanOrEqual(1)

    unmount()

    expect(firstUnsubscribe).toHaveBeenCalledTimes(1)

    renderWithClient(
      <MemoryRouter>
        <TerminalPane session={terminalSession({ id: 5 })} />
      </MemoryRouter>
    )

    await waitFor(() =>
      expect(actionCable.createSubscription).toHaveBeenCalledWith(
        { channel: "TerminalChannel", session_id: 5 },
        expect.objectContaining({ connected: expect.any(Function), received: expect.any(Function) })
      )
    )
    expect(actionCable.createConsumer).toHaveBeenCalledTimes(consumerCreationsAfterFirstMount)
  })

  it("opens and fits TerminalPane only after the pane has measurable dimensions", async () => {
    rectSpy?.mockReturnValue({
      bottom: 0,
      height: 0,
      left: 0,
      right: 0,
      top: 0,
      width: 0,
      x: 0,
      y: 0,
      toJSON: () => ({})
    })

    renderWithClient(
      <MemoryRouter>
        <TerminalPane session={terminalSession({ id: 6 })} />
      </MemoryRouter>
    )

    expect(xtermMock.open).not.toHaveBeenCalled()
    expect(xtermMock.fit).not.toHaveBeenCalled()

    rectSpy?.mockReturnValue({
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

    window.dispatchEvent(new Event("resize"))
    await waitFor(() => expect(xtermMock.open).toHaveBeenCalled())
    expect(xtermMock.fit).toHaveBeenCalled()
  })

  it("writes replay frames to the terminal before live output", async () => {
    const subscription = { perform: vi.fn(), unsubscribe: vi.fn() }
    actionCable.createSubscription.mockReturnValue(subscription)

    renderWithClient(
      <MemoryRouter>
        <TerminalPane session={terminalSession({ id: 5 })} />
      </MemoryRouter>
    )
    await waitFor(() => expect(actionCable.createSubscription).toHaveBeenCalled())
    const mixin = (actionCable.createSubscription.mock.calls[0] as unknown as [unknown, { received(data: { type: string; data?: string }): void }])[1]

    mixin.received({ type: "replay", data: btoa("scrollback history") })
    expect(await screen.findByText("scrollback history")).toBeVisible()

    mixin.received({ type: "output", data: btoa("live output") })
    expect(await screen.findByText("scrollback historylive output")).toBeVisible()
  })

  // Terminal reaches the sidebar as a sidebar_page now, and its badge through
  // the generic badge_api_path the chrome polls -- core no longer knows what
  // is being counted.
  const sidebarPage = {
    id: "terminal",
    label: "Terminal",
    path: "/terminal",
    paths: ["/terminal"],
    order: 40,
    icon: "terminal",
    badge_api_path: "/api/v1/app/terminal_sessions/open_count"
  }

  it("renders the sidebar Terminal item and its live badge", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path.startsWith("/api/v1/app/sidebar_pages")) return Promise.resolve(jsonResponse({ pages: [sidebarPage] }))
      if (path.startsWith("/api/v1/app/terminal_sessions/open_count")) return Promise.resolve(jsonResponse({ count: 2 }))
      if (path.startsWith("/api/v1/app/chats")) return Promise.resolve(jsonResponse({ groups: [], chats: [], pagination: { total: 0 } }))
      return Promise.resolve(jsonResponse(bootstrapPayload({ feature_flags: { v2_ui: true } })))
    })

    // A neutral route that isn't Terminal's own path and doesn't match any
    // primary nav item's own subnav (unlike "/repositories", which now has
    // a smart-folder subnav that would need its own fetch mock).
    renderWithClient(
      <MemoryRouter initialEntries={["/app-shell/settings"]}>
        <AppChromeV2 initialBootstrap={bootstrapPayload({ feature_flags: { v2_ui: true } })}>
          <main>Dashboard</main>
        </AppChromeV2>
      </MemoryRouter>
    )

    const primaryNav = await screen.findByRole("navigation", { name: "Primary" })
    const terminal = await within(primaryNav).findByRole("link", { name: /Terminal/ })
    expect(terminal).toHaveAttribute("href", "/app-shell/terminal")
    expect(await within(terminal).findByText("2")).toBeVisible()
  })

  it("hides the sidebar Terminal badge when there are no running sessions", async () => {
    let count = 1
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path.startsWith("/api/v1/app/sidebar_pages")) return Promise.resolve(jsonResponse({ pages: [sidebarPage] }))
      if (path.startsWith("/api/v1/app/terminal_sessions/open_count")) return Promise.resolve(jsonResponse({ count }))
      if (path.startsWith("/api/v1/app/chats")) return Promise.resolve(jsonResponse({ groups: [], chats: [], pagination: { total: 0 } }))
      return Promise.resolve(jsonResponse(bootstrapPayload({ feature_flags: { v2_ui: true } })))
    })

    // A neutral route that isn't Terminal's own path and doesn't match any
    // primary nav item's own subnav (unlike "/repositories", which now has
    // a smart-folder subnav that would need its own fetch mock).
    const { queryClient } = renderWithClient(
      <MemoryRouter initialEntries={["/app-shell/settings"]}>
        <AppChromeV2 initialBootstrap={bootstrapPayload({ feature_flags: { v2_ui: true } })}>
          <main>Dashboard</main>
        </AppChromeV2>
      </MemoryRouter>
    )

    const primaryNav = await screen.findByRole("navigation", { name: "Primary" })
    const terminal = await within(primaryNav).findByRole("link", { name: /Terminal/ })
    expect(await within(terminal).findByText("1")).toBeVisible()

    count = 0
    await queryClient.refetchQueries({ type: "active" })
    await waitFor(() => expect(within(terminal).queryByText("1")).not.toBeInTheDocument())
    expect(terminal).toHaveAccessibleName("Terminal")
    expect(within(terminal).queryByText("0")).not.toBeInTheDocument()
  })
})

function renderTerminalRoute(path = "/terminal", bootstrap = bootstrapPayload()) {
  return renderWithClient(
    <MemoryRouter initialEntries={[path]}>
      <TerminalRoute />
    </MemoryRouter>,
    bootstrap
  )
}

function renderWithClient(ui: ReactElement, bootstrap?: BootstrapPayload) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  if (bootstrap) queryClient.setQueryData(["bootstrap"], bootstrap)

  return { queryClient, ...render(<QueryClientProvider client={queryClient}>{ui}</QueryClientProvider>) }
}

// Mocked fetch answers every URL with this body, so it carries both the sessions and
// workspaces endpoint shapes.
function terminalSessionsPayload(
  overrides: Partial<TerminalSessionsPayload & TerminalWorkspacesPayload> = {}
): TerminalSessionsPayload & TerminalWorkspacesPayload {
  return {
    sessions: [
      terminalSession({ id: 1, name: "Scratch", working_directory: "/app" }),
      terminalSession({ id: 2, name: "Deploy shell", working_directory: "/syrus-home/.syrus/workflows/99" })
    ],
    workspaces: [
      workspace({
        key: "worker:local",
        id: "worker:local",
        label: "Scratch on local",
        working_directory: "/app",
        kind: "worker",
        section: "workers",
        section_title: "Workers"
      }),
      workspace({
        key: "workflow:99",
        id: 99,
        label: "WF-99 - Build terminal",
        working_directory: "/syrus-home/.syrus/workflows/99",
        kind: "workflow",
        section: "interesting_workflows",
        section_title: "Interesting workflows",
        workflow_id: 99
      })
    ],
    ...overrides
  }
}

function workspace(overrides: Partial<TerminalWorkspacesPayload["workspaces"][number]> = {}): TerminalWorkspacesPayload["workspaces"][number] {
  return {
    key: "workflow:99",
    id: 99,
    label: "WF-99 - Build terminal",
    secondary_text: "acme/widgets · JOB-99 · failed",
    working_directory: "/syrus-home/.syrus/workflows/99",
    kind: "workflow",
    section: "interesting_workflows",
    section_title: "Interesting workflows",
    actionability: "needs attention",
    workflow_id: 99,
    default_visible: true,
    search_text: "wf-99 build terminal acme widgets",
    ...overrides
  }
}

function terminalSession(overrides: Partial<TerminalSessionRecord> = {}): TerminalSessionRecord {
  return {
    id: 1,
    name: "Scratch",
    working_directory: "/app",
    started_at: "2026-06-27T12:00:00Z",
    finished_at: null,
    outcome: null,
    workflow_id: null,
    chat_session_id: null,
    worker_hostname: null,
    worker_storage_key: null,
    queue_name: null,
    workspace_kind: null,
    ...overrides
  }
}

function bootstrapPayload(overrides: Partial<BootstrapPayload> = {}): BootstrapPayload {
  return {
    v: 1,
    current_user: {
      id: 1,
      email_address: "operator@example.com",
      display_name: "Operator",
      admin: true,
      role: "developer",
      agent_provider: "claude",
      chat_provider: null,
      theme: "light",
      locale: "en"
    },
    team_user_count: 1,
    app: { revision: "dev", revision_url: null, version: null, built_at: null, bug_report_mode: null, report_issue_repo_slug: "tkadauke/syrus" },
    public: {
      first_signup: false,
      signups_open: false,
      signup_path: "/users/new",
      sign_in_path: "/session/new",
      docs_url: "https://syrus.dev/docs/getting-started",
      evaluation_url: "https://syrus.dev/docs/deployment/docker-compose"
    },
    setup: null,
    csrf_token: "csrf-token",
    unread_notifications_count: 0,
    feature_flags: {},
    ...overrides
  }
}

// Each call gets a fresh Response: the picker now issues several reads (sessions + workspaces).
function mockFetchBody(body: unknown) {
  return vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(body)))
}
