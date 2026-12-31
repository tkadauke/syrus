import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { postJson } from "../../api/client"
import { NavigationClient } from "../../navigation/client"
import type { Descriptor, Manifest, Target } from "../../navigation/types"
import { GoToDialog } from "./GoToDialog"
import { GoToExtensionsProvider, type GoToExtensions } from "./extensions"

vi.mock("../../api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../api/client")>()),
  postJson: vi.fn()
}))

type Body = { provider: string; query: string; category: string; scope: string }
type Reply = { targets: Target[]; failed?: boolean; scope?: string; advancedSearch?: { url: string; title?: string } }

const provider = (id: string, owns: string[], routes: string[], extra: Partial<Descriptor> = {}): Descriptor => ({
  id,
  plugin: id.split(".")[0],
  categories: ["jobs", "chats", "epics"],
  minQueryLength: 1,
  order: 1,
  owns,
  routes,
  ...extra
})

const slugs = provider("core.slugs", ["slug:JOB", "slug:EPIC"], ["/jobs/:id", "/epics/:id"], { pattern: "^[a-zA-Z0-9]", minQueryLength: 2 })
const digits = provider("core.digits", ["entity:run"], ["/runs/:id"], { categories: ["jobs"], pattern: "^[0-9]" })
const jobs = provider("core.jobs", ["entity:job"], ["/jobs/:id"], { categories: ["jobs"], order: 2, anchorParam: "message" })
const content = provider("search.content", ["entity:chat"], ["/chats/:id", "/search"], {
  categories: ["chats", "jobs"],
  order: 3,
  anchorParam: "message",
  minQueryLength: 3
})
const manifest = (...providers: Descriptor[]): Manifest => ({ scope: "user-a", tabs: [], providers })

const job = (n: number, title: string, extra: Partial<Target> = {}): Target => ({
  id: `entity:job:${n}`,
  owner: "core.jobs",
  title,
  url: `/jobs/${n}`,
  category: "jobs",
  ...extra
})
const nav = (id: string, title: string, url: string, extra: Partial<Target> = {}): Target => ({
  id: `page:${id}:sidebar`,
  owner: "core.navigation",
  title,
  url,
  category: "navigation",
  breadcrumbs: ["Workspace"],
  ...extra
})
const pages = [nav("dashboard", "Dashboard", "/dashboard/jobs"), nav("queue", "Landing queue", "/admin/queue")]

type Pending = { body: Body; resolve: (reply: Reply) => void; reject: (error: Error) => void }
let pending: Pending[] = []
let handlers: Record<string, (body: Body) => Reply | Promise<Reply> | "hold"> = {}

beforeEach(() => {
  pending = []
  handlers = {}
  vi.mocked(postJson).mockImplementation(((_url: string, raw: unknown) => {
    const body = raw as Body
    const handled = handlers[body.provider]?.(body) ?? { targets: [] }
    if (handled !== "hold") return Promise.resolve(handled).then((reply) => ({ failed: false, scope: body.scope, ...reply }))
    return new Promise((resolve, reject) => pending.push({ body, reject, resolve: (reply) => resolve({ failed: false, scope: body.scope, ...reply }) }))
  }) as never)
})
afterEach(() => {
  vi.mocked(postJson).mockReset()
  vi.useRealTimers()
})

function setup(providers: Descriptor[], extensions: GoToExtensions = {}, targets: Target[] = pages) {
  const navigate = vi.fn()
  const current = manifest(...providers)
  const client = new NavigationClient(
    () => current,
    () => undefined
  )
  const result = render(
    <GoToExtensionsProvider value={extensions}>
      <GoToDialog client={client} manifest={current} navigate={navigate} onClose={vi.fn()} open prefix="" targets={targets} />
    </GoToExtensionsProvider>
  )
  return { navigate, client, input: screen.getByRole("combobox"), ...result }
}
const type = (input: HTMLElement, value: string) => fireEvent.change(input, { target: { value } })
const rowTitles = () => screen.queryAllByRole("option").map((option) => option.querySelector("b")?.textContent)
const rowMatching = (pattern: RegExp) => screen.queryAllByRole("option").find((option) => pattern.test(option.textContent ?? ""))
const findRow = (pattern: RegExp) =>
  waitFor(() => {
    const row = rowMatching(pattern)
    if (!row) throw new Error(`no row matches ${pattern}`)
    return row
  })
const getRow = (pattern: RegExp) => rowMatching(pattern) as HTMLElement
const queryRow = (pattern: RegExp) => rowMatching(pattern) ?? null
const settle = () => act(async () => void (await Promise.resolve()))

describe("live provider coordination", () => {
  it("shows fast results while a slow provider is still loading, then merges the late page", async () => {
    handlers["core.jobs"] = () => ({ targets: [job(1, "Landing fix")] })
    handlers["search.content"] = () => "hold"
    const { input } = setup([jobs, content])
    type(input, "landing")
    // The local page answers immediately; the remote ones arrive later and never block it.
    expect(rowTitles()).toEqual(["Landing queue"])
    expect(await findRow(/Landing fix/)).toBeInTheDocument()
    expect(screen.getByTestId("goto-status")).toHaveTextContent("Searching more sources…")
    await waitFor(() => expect(pending).toHaveLength(1))
    act(() =>
      pending[0].resolve({ targets: [{ id: "entity:chat:9", owner: "search.content", title: "Chat about landing", url: "/chats/9", category: "chats" }] })
    )
    expect(await findRow(/Chat about landing/)).toBeInTheDocument()
    await waitFor(() => expect(screen.queryByTestId("goto-status")).not.toBeInTheDocument())
  })

  it("debounces ordinary text but dispatches a recognized slug and bare digits at once", async () => {
    vi.useFakeTimers()
    const { input } = setup([slugs, jobs])
    type(input, "landing")
    expect(postJson).not.toHaveBeenCalled()
    await act(async () => void vi.advanceTimersByTime(149))
    expect(postJson).not.toHaveBeenCalled()
    await act(async () => void vi.advanceTimersByTime(2))
    expect(
      vi
        .mocked(postJson)
        .mock.calls.map((call) => (call[1] as Body).provider)
        .sort()
    ).toEqual(["core.jobs", "core.slugs"])
    vi.mocked(postJson).mockClear()
    type(input, "job 4812")
    expect(vi.mocked(postJson).mock.calls.map((call) => (call[1] as Body).provider)).toContain("core.slugs")
    vi.mocked(postJson).mockClear()
    type(input, "4812")
    expect(vi.mocked(postJson).mock.calls.map((call) => (call[1] as Body).provider)).toContain("core.slugs")
  })

  it("queries only eligible providers for the active tab and query length", async () => {
    const { input } = setup([digits, jobs, content])
    type(input, "ab")
    await waitFor(() => expect(postJson).toHaveBeenCalled())
    // "ab" is below the content provider's minimum and does not match the digits pattern.
    expect(vi.mocked(postJson).mock.calls.map((call) => (call[1] as Body).provider)).toEqual(["core.jobs"])
  })

  it("aborts superseded work and ignores a late page for an older query", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input } = setup([jobs])
    type(input, "first")
    await waitFor(() => expect(pending).toHaveLength(1))
    type(input, "second")
    await waitFor(() => expect(pending).toHaveLength(2))
    act(() => pending[0].resolve({ targets: [job(1, "First answer")] }))
    await settle()
    expect(queryRow(/First answer/)).not.toBeInTheDocument()
    act(() => pending[1].resolve({ targets: [job(2, "Second answer")] }))
    expect(await findRow(/Second answer/)).toBeInTheDocument()
  })

  it("ignores a late page after the tab changes and sends the tab's category", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input } = setup([jobs, content])
    type(input, "landing")
    await waitFor(() => expect(pending.length).toBeGreaterThan(0))
    fireEvent.click(screen.getByRole("button", { name: "Chats" }))
    act(() => pending.forEach((entry) => entry.resolve({ targets: [job(1, "Stale job")] })))
    await settle()
    expect(queryRow(/Stale job/)).not.toBeInTheDocument()
    await waitFor(() => expect(vi.mocked(postJson).mock.calls.some((call) => (call[1] as Body).category === "chats")).toBe(true))
  })

  it("never opens a stale result: Enter while a recognized slug is in flight waits for the answer", async () => {
    handlers["core.slugs"] = () => "hold"
    const { input, navigate } = setup([slugs], {}, [nav("jobs", "Job board", "/dashboard/jobs", { aliases: ["job"] })])
    type(input, "job 7")
    await waitFor(() => expect(pending).toHaveLength(1))
    fireEvent.keyDown(input, { key: "Enter" })
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).not.toHaveBeenCalled()
    act(() => pending[0].resolve({ targets: [{ id: "slug:JOB:7", owner: "core.slugs", title: "Seven", url: "/jobs/7", category: "jobs", slug: "JOB-7" }] }))
    await waitFor(() => expect(navigate).toHaveBeenCalledWith("/jobs/7"))
    expect(navigate).toHaveBeenCalledTimes(1)
  })

  it("does not open a row that belongs to a replaced query", async () => {
    handlers["core.jobs"] = (body) => (body.query === "alpha" ? { targets: [job(1, "Alpha job")] } : "hold")
    const { input, navigate } = setup([jobs], {}, [])
    type(input, "alpha")
    await findRow(/Alpha job/)
    type(input, "beta")
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).not.toHaveBeenCalled()
  })

  it("keeps one selected page when a live result replaces its sidebar identity", async () => {
    const catalog = provider("core.pages", ["page:core.repositories"], ["/repositories"], { categories: ["navigation"] })
    const local = nav("repositories", "Repositories", "/repositories")
    const page = { ...local, owner: catalog.id, id: "page:core.repositories:global", description: "Browse projects" }
    handlers[catalog.id] = () => ({ targets: [page] })
    const onVisit = vi.fn()
    const { input } = setup([catalog], { onVisit }, [nav("reports", "Reports", "/reports"), local])
    type(input, "rep")
    fireEvent.keyDown(input, { key: "ArrowDown" })
    expect(getRow(/Repositories/)).toHaveAttribute("aria-selected", "true")

    const result = await findRow(/Browse projects/)
    expect(rowTitles().filter((title) => title === "Repositories")).toHaveLength(1)
    expect(result).toHaveAttribute("aria-selected", "true")
    fireEvent.keyDown(input, { key: "Enter" })
    expect(onVisit).toHaveBeenCalledWith(expect.objectContaining({ id: page.id, owner: page.owner }), true)
  })

  it("collapses duplicate sources into one row that keeps the best match, safe excerpt and message anchor", async () => {
    handlers["core.jobs"] = () => ({ targets: [{ ...job(12, "Checkout bug"), matchKind: "prefix" }] })
    handlers["search.content"] = () => ({
      targets: [{ ...job(12, "Checkout bug"), matchKind: "content", excerpt: "…the checkout phrase appears here…", deepLink: "/jobs/12?message=m5" }]
    })
    const { input, navigate } = setup([jobs, content], {}, [])
    type(input, "checkout")
    await findRow(/phrase appears/)
    expect(screen.getAllByRole("option")).toHaveLength(1)
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).toHaveBeenCalledWith("/jobs/12?message=m5")
  })

  it("renders unsafe snippets as inert text", async () => {
    const hostile = `<img src=x onerror="window.__pwned=1"> checkout ‮<script>alert(1)</script>`
    handlers["core.jobs"] = () => ({ targets: [{ ...job(3, "Checkout <b>bold</b>"), matchKind: "content", excerpt: hostile }] })
    const { input, container } = setup([jobs], {}, [])
    type(input, "checkout")
    const option = await screen.findByRole("option")
    expect(option).toHaveTextContent("<img src=x")
    expect(option).toHaveTextContent("Checkout <b>bold</b>")
    expect(document.querySelector("img, script, b b")).toBeNull()
    expect(container.ownerDocument.querySelector("[onerror]")).toBeNull()
    expect((window as unknown as { __pwned?: number }).__pwned).toBeUndefined()
    expect(option.textContent).not.toContain("‮")
  })

  it("distinguishes partial, unavailable, empty and loading states and keeps local results usable", async () => {
    handlers["core.jobs"] = () => ({ targets: [job(1, "Landing fix")], failed: true })
    handlers["search.content"] = () => ({ targets: [] })
    const { input, navigate } = setup([jobs, content])
    type(input, "landing")
    await waitFor(() => expect(screen.getByTestId("goto-status")).toHaveTextContent("Some results could not be loaded"))
    expect(getRow(/Landing fix/)).toBeInTheDocument()
    expect(screen.getByRole("status")).toHaveTextContent("some results could not be loaded")
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).toHaveBeenCalled()
  })

  it("says search is unavailable when every provider failed and nothing matched", async () => {
    handlers["core.jobs"] = () => Promise.reject(new Error("down"))
    const { input } = setup([jobs], {}, [])
    type(input, "zzz")
    expect(await screen.findByTestId("goto-empty")).toHaveTextContent("Search is temporarily unavailable")
    type(input, "")
    handlers["core.jobs"] = () => ({ targets: [] })
    type(input, "qqq")
    await waitFor(() => expect(screen.getByTestId("goto-empty")).toHaveTextContent("No matching destinations"))
  })

  it("shows a loading state before any provider answers", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input } = setup([jobs], {}, [])
    type(input, "landing")
    expect(await screen.findByTestId("goto-loading")).toBeInTheDocument()
    expect(screen.getByRole("listbox")).toHaveAttribute("aria-busy", "true")
  })

  it("shows a provider-supplied advanced search link last, and only when valid", async () => {
    handlers["core.jobs"] = () => ({ targets: [job(1, "Landing fix")] })
    handlers["search.content"] = () => ({ targets: [], advancedSearch: { url: "/search?q=landing" } })
    const { input, navigate } = setup([jobs, content])
    type(input, "landing")
    const link = await findRow(/View all search results/)
    const options = screen.getAllByRole("option")
    expect(options[options.length - 1]).toBe(link)
    fireEvent.click(link)
    expect(navigate).toHaveBeenCalledWith("/search?q=landing")
  })

  it("drops an advanced link outside the provider's routes", async () => {
    handlers["search.content"] = () => ({ targets: [], advancedSearch: { url: "/admin/queue" } })
    const { input } = setup([content], {}, [])
    type(input, "landing")
    await waitFor(() => expect(postJson).toHaveBeenCalled())
    await settle()
    expect(queryRow(/View all/)).not.toBeInTheDocument()
  })

  it("filters scoped tabs by target category: a folder is navigation, its contents are Jobs", async () => {
    const folder = nav("blocked", "Blocked jobs", "/dashboard/jobs?folder=blocked", {
      id: "folder:jobs:global:builtin:blocked",
      breadcrumbs: ["Dashboard", "Jobs"]
    })
    handlers["core.jobs"] = () => ({ targets: [job(1, "Blocked deploy")] })
    const { input } = setup([jobs], {}, [folder])
    type(input, "blocked")
    await findRow(/Blocked deploy/)
    expect(rowTitles()).toEqual(expect.arrayContaining(["Blocked jobs", "Blocked deploy"]))
    fireEvent.click(screen.getByRole("button", { name: "Jobs" }))
    await waitFor(() => expect(rowTitles()).toEqual(["Blocked deploy"]))
    fireEvent.click(screen.getByRole("button", { name: "Navigation" }))
    await waitFor(() => expect(rowTitles()).toEqual(["Blocked jobs"]))
  })

  it("falls back to All when the active plugin tab disappears", async () => {
    const tab = { id: "library.books" as const, labelKey: "Books", order: 9 }
    const withTab: Manifest = { scope: "user-a", tabs: [tab], providers: [] }
    const client = new NavigationClient(
      () => withTab,
      () => undefined
    )
    const props = { navigate: vi.fn(), onClose: vi.fn(), open: true, prefix: "", targets: pages, client }
    const view = render(<GoToDialog {...props} manifest={withTab} />)
    fireEvent.click(screen.getByRole("button", { name: "Books" }))
    expect(screen.getByRole("button", { name: "Books", pressed: true })).toBeInTheDocument()
    view.rerender(<GoToDialog {...props} manifest={{ scope: "user-a", tabs: [], providers: [] }} />)
    expect(screen.queryByRole("button", { name: "Books" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "All", pressed: true })).toBeInTheDocument()
  })

  it("keeps the manually chosen row by identity while better results arrive, and rows stay put under the pointer", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input } = setup([jobs], {}, [nav("a", "Plan notes", "/a"), nav("b", "Plan board", "/b"), nav("c", "Plan list", "/c")])
    type(input, "plan")
    expect(rowTitles()).toEqual(["Plan notes", "Plan board", "Plan list"])
    fireEvent.keyDown(input, { key: "ArrowDown" })
    expect(getRow(/Plan board/)).toHaveAttribute("aria-selected", "true")
    await waitFor(() => expect(pending).toHaveLength(1))
    act(() => pending[0].resolve({ targets: [job(1, "Plan"), job(2, "Plan zero")] }))
    await findRow(/Plan zero/)
    // The exact "Plan" match is stronger than anything shown, yet nothing moved and the choice held.
    expect(rowTitles()).toEqual(["Plan notes", "Plan board", "Plan list", "Plan", "Plan zero"])
    expect(getRow(/Plan board/)).toHaveAttribute("aria-selected", "true")
    expect(input).toHaveAttribute("aria-activedescendant", getRow(/Plan board/).id)
  })

  it("lets a stronger late result become the default until the user moves", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input, navigate } = setup([jobs], {}, [nav("a", "Plan notes", "/a")])
    type(input, "plan")
    await waitFor(() => expect(pending).toHaveLength(1))
    act(() => pending[0].resolve({ targets: [job(1, "Plan")] }))
    await findRow(/^Plan\b(?! notes)/)
    expect(rowTitles()[0]).toBe("Plan")
    expect(screen.getAllByRole("option")[0]).toHaveAttribute("aria-selected", "true")
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).toHaveBeenCalledWith("/jobs/1")
  })

  it("freezes row order while a touch or pointer is on the list", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input } = setup([jobs], {}, [nav("a", "Plan notes", "/a")])
    type(input, "plan")
    fireEvent.touchStart(screen.getByRole("listbox"))
    await waitFor(() => expect(pending).toHaveLength(1))
    act(() => pending[0].resolve({ targets: [job(1, "Plan")] }))
    await findRow(/^Plan\b(?! notes)/)
    expect(rowTitles()).toEqual(["Plan notes", "Plan"])
  })

  it("uses the per-user scoring hook only to order equally good rows", () => {
    const { input } = setup([], { personalScore: (target) => (target.title === "Plan list" ? 80 : 0) }, [
      nav("a", "Plan notes", "/a"),
      nav("b", "Plan list", "/b"),
      nav("c", "Plan", "/c")
    ])
    type(input, "plan")
    expect(rowTitles()).toEqual(["Plan", "Plan list", "Plan notes"])
  })

  it("bounds the total list", () => {
    const many = Array.from({ length: 120 }, (_, i) => nav(`n${i}`, `Item ${i}`, `/n${i}`))
    const { input } = setup([], {}, many)
    type(input, "item")
    expect(screen.getAllByRole("option").length).toBeLessThanOrEqual(50)
  })

  it("treats a patternless provider that owns the slug prefix as a recognized slug: immediate dispatch and queued Enter", async () => {
    const incidents = provider("incidents.lookup", ["slug:INC"], ["/incidents/:id"], { categories: ["all"] })
    handlers["incidents.lookup"] = () => "hold"
    const { input, navigate } = setup([incidents], {}, [nav("inc", "Incident board", "/incidents", { aliases: ["inc"] })])
    type(input, "INC-12")
    // No debounce: the lookup is already in flight.
    await waitFor(() => expect(pending).toHaveLength(1))
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).not.toHaveBeenCalled()
    act(() =>
      pending[0].resolve({
        targets: [{ id: "slug:INC:12", owner: "incidents.lookup", title: "Outage", url: "/incidents/12", category: "all", slug: "INC-12" }]
      })
    )
    await waitFor(() => expect(navigate).toHaveBeenCalledWith("/incidents/12"))
  })

  it("does not evict the manually selected last row when a stronger late result arrives in a full list", async () => {
    handlers["core.jobs"] = () => "hold"
    const many = Array.from({ length: 50 }, (_, i) => nav(`n${i}`, `Item ${String(i).padStart(2, "0")}`, `/n${i}`))
    const { input, navigate } = setup([jobs], {}, many)
    type(input, "item")
    for (let i = 0; i < 60; i++) fireEvent.keyDown(input, { key: "ArrowDown" })
    const selected = screen.getAllByRole("option").find((option) => option.getAttribute("aria-selected") === "true")
    expect(selected?.getAttribute("data-target-id")).toBe("page:n49:sidebar")
    await waitFor(() => expect(pending).toHaveLength(1))
    act(() => pending[0].resolve({ targets: [job(1, "Item")] }))
    await settle()
    const after = screen.getAllByRole("option").find((option) => option.getAttribute("aria-selected") === "true")
    expect(after?.getAttribute("data-target-id")).toBe("page:n49:sidebar")
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).toHaveBeenCalledWith("/n49")
  })

  it("drops earlier results and a queued Enter the moment a provider rejects the scope", async () => {
    handlers["core.slugs"] = () => "hold"
    handlers["core.jobs"] = () => ({ targets: [job(7, "Job seven")] })
    const stale = vi.fn()
    const current = manifest(slugs, jobs)
    const client = new NavigationClient(() => current, stale)
    const navigate = vi.fn()
    render(<GoToDialog client={client} manifest={current} navigate={navigate} onClose={vi.fn()} open prefix="" targets={[]} />)
    const input = screen.getByRole("combobox")
    type(input, "job 7")
    await findRow(/Job seven/)
    await waitFor(() => expect(pending).toHaveLength(1))
    fireEvent.keyDown(input, { key: "Enter" })
    act(() => pending[0].resolve({ targets: [], scope: "user-b" }))
    await waitFor(() => expect(stale).toHaveBeenCalled())
    expect(queryRow(/Job seven/)).toBeNull()
    await settle()
    expect(navigate).not.toHaveBeenCalled()
  })

  it("opens the best ranked hit, not the frozen first row, when Enter is queued over a hovered list", async () => {
    handlers["core.slugs"] = () => "hold"
    handlers["core.jobs"] = () => ({ targets: [job(1, "Job 7 notes")] })
    const { input, navigate } = setup([slugs, jobs], {}, [])
    type(input, "job 7")
    await findRow(/Job 7 notes/)
    await waitFor(() => expect(pending).toHaveLength(1))
    fireEvent.mouseEnter(screen.getByRole("listbox"))
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).not.toHaveBeenCalled()
    act(() => pending[0].resolve({ targets: [{ id: "slug:JOB:7", owner: "core.slugs", title: "Seven", url: "/jobs/7", category: "jobs", slug: "JOB-7" }] }))
    await waitFor(() => expect(navigate).toHaveBeenCalledTimes(1))
    expect(navigate).toHaveBeenCalledWith("/jobs/7")
  })

  it("stops freezing row order once the touch ends", async () => {
    handlers["core.jobs"] = () => "hold"
    const { input } = setup([jobs], {}, [nav("a", "Plan notes", "/a")])
    type(input, "plan")
    const list = screen.getByRole("listbox")
    fireEvent.touchStart(list)
    fireEvent.touchEnd(list)
    await waitFor(() => expect(pending).toHaveLength(1))
    act(() => pending[0].resolve({ targets: [job(1, "Plan")] }))
    await findRow(/^Plan\b(?! notes)/)
    expect(rowTitles()).toEqual(["Plan", "Plan notes"])
  })

  it("opens the exact slug hit even when a hovered list is already full", async () => {
    handlers["core.slugs"] = () => "hold"
    const many = Array.from({ length: 50 }, (_, i) => nav(`n${i}`, `Job 7 weak ${String(i).padStart(2, "0")}`, `/n${i}`))
    const { input, navigate } = setup([slugs], {}, many)
    type(input, "job 7")
    await waitFor(() => expect(pending).toHaveLength(1))
    fireEvent.mouseEnter(screen.getAllByRole("option")[49])
    fireEvent.keyDown(input, { key: "Enter" })
    expect(navigate).not.toHaveBeenCalled()
    act(() => pending[0].resolve({ targets: [{ id: "slug:JOB:7", owner: "core.slugs", title: "Seven", url: "/jobs/7", category: "jobs", slug: "JOB-7" }] }))
    await waitFor(() => expect(navigate).toHaveBeenCalledWith("/jobs/7"))
  })

  it("keeps the hovered last row's destination when a best hit arrives in a full list", async () => {
    handlers["core.slugs"] = () => "hold"
    const many = Array.from({ length: 50 }, (_, i) => nav(`n${i}`, `Job 7 weak ${String(i).padStart(2, "0")}`, `/n${i}`))
    const { input, navigate } = setup([slugs], {}, many)
    type(input, "job 7")
    await waitFor(() => expect(pending).toHaveLength(1))
    const last = screen.getAllByRole("option")[49]
    expect(last).toHaveTextContent("Job 7 weak 49")
    fireEvent.mouseEnter(last)
    act(() => pending[0].resolve({ targets: [{ id: "slug:JOB:7", owner: "core.slugs", title: "Seven", url: "/jobs/7", category: "jobs", slug: "JOB-7" }] }))
    await findRow(/Seven/)
    const rows = screen.getAllByRole("option")
    expect(rows).toHaveLength(50)
    expect(rows[49]).toHaveTextContent("Job 7 weak 49")
    fireEvent.click(rows[49])
    expect(navigate).toHaveBeenCalledWith("/n49")
  })
})
