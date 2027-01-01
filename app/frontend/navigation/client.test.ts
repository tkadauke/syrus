import { afterEach, describe, expect, it, vi } from "vitest"
import { postJson } from "../api/client"
import { registerPluginContribution } from "../pluginContributionRegistry"
import { withRoutePrefix } from "../lib/routing"
import { keys, tabs } from "./catalog"
import { NavigationClient } from "./client"
import type { Context, Descriptor, Manifest, Provider, Target } from "./types"

vi.mock("../api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../api/client")>()),
  postJson: vi.fn()
}))

const books: Descriptor = {
  id: "library.books",
  plugin: "library",
  categories: ["navigation"],
  minQueryLength: 2,
  order: 1,
  owns: ["entity:library.book"],
  routes: ["/books/:id"],
  local: true,
  pattern: "^[a-z]"
}
const row: Target = {
  id: keys.entity("library.book", 1),
  owner: books.id,
  title: "Book",
  category: "navigation",
  url: "/books/1"
}
const ctx: Context = { category: "all", limit: 10, signal: new AbortController().signal }
const cleanup: Array<() => void> = []
function setup(providers = [books]) {
  const manifest: Manifest = { providers, tabs: [], scope: "user-a" }
  const stale = vi.fn()
  const client = new NavigationClient(() => manifest, stale)
  cleanup.push(() => client.dispose())
  return { client, manifest, stale }
}

function install(provider: Provider) {
  const remove = registerPluginContribution("navigation_provider", "library", "books", { default: provider })!
  cleanup.push(remove)
  return remove
}

afterEach(() => {
  cleanup
    .splice(0)
    .reverse()
    .forEach((dispose) => dispose())
  vi.resetAllMocks()
  vi.useRealTimers()
})

describe("navigation", () => {
  const sources = Array.from({ length: 12 }, (_, index): Descriptor => ({
    ...books,
    id: `library.records${index}`,
    local: false,
    categories: ["jobs"],
    owns: [`entity:library.record${index}`]
  }))
  const folders = { ...books, local: false, id: "core.folders", owns: ["folder:epic"], routes: ["/dashboard/epics?smart_folder_id=:folder_id"] }
  const blocked = { ...row, owner: folders.id, id: keys.folder("epic", "epics_blocked"), title: "Blocked", url: "/dashboard/epics?smart_folder_id=9" }

  function useSearchClock() {
    vi.useFakeTimers()
    const timeout = vi.spyOn(AbortSignal, "timeout").mockImplementation((ms) => {
      const controller = new AbortController()
      setTimeout(() => controller.abort(), ms)
      return controller.signal
    })
    cleanup.push(() => timeout.mockRestore())
  }

  function searchReply(body: unknown, answer: (id: string) => { targets: Target[]; failed: boolean }) {
    const { provider, providers, scope } = body as { provider: string; providers?: string[]; scope: string }
    return providers ? { scope, batches: Object.fromEntries(providers.map((id) => [id, answer(id)])) } : { scope, ...answer(provider) }
  }

  it("finds an exact title from the last plugin despite slow request setup in All", async () => {
    useSearchClock()
    const { client } = setup([folders, ...sources, { ...books, local: false }])
    const sketch = { ...row, title: "Onboarding sketch" }
    vi.mocked(postJson).mockImplementation(async (_, body) => {
      // Each round trip succeeds within its deadline. Enough separate requests
      // exhaust the overall search budget before the last owner can respond.
      await new Promise((resolve) => setTimeout(resolve, 1800))
      return searchReply(body, (id) => ({ targets: id === books.id ? [sketch] : [], failed: false }))
    })
    const result = client.search("onboarding sketch", ctx)
    await vi.advanceTimersByTimeAsync(6000)
    expect(await result).toEqual([sketch])
  })

  it("keeps Navigation folder matches in All when the server has limited capacity", async () => {
    const { client, manifest } = setup([...sources, folders])
    let busy = 0
    vi.mocked(postJson).mockImplementation(async (_, body) => {
      const overloaded = ++busy > 4
      await Promise.resolve()
      busy--
      return searchReply(body, (id) => ({ failed: overloaded, targets: id === folders.id && !overloaded ? [blocked] : [] }))
    })
    expect(await client.search("blocked", { ...ctx, category: "navigation" })).toEqual([blocked])
    const batches = vi.fn()
    expect(await client.search("blocked", ctx, batches)).toEqual([blocked])
    expect(batches.mock.calls.map(([batch]) => batch.source)).toEqual(expect.arrayContaining(manifest.providers.map((entry) => entry.id)))
    expect(batches.mock.calls.every(([batch]) => !batch.failed)).toBe(true)
  })

  it("publishes folders ahead of stalled record sources and drops queued work on cancellation", async () => {
    const { client, manifest } = setup([...sources, folders])
    const controller = new AbortController()
    const started: string[] = []
    vi.mocked(postJson).mockImplementation(async (_, body) => {
      const { provider, providers } = body as { provider: string; providers?: string[] }
      started.push(...(providers ?? [provider]))
      if (provider !== folders.id) return new Promise(() => {})
      return { scope: manifest.scope, targets: [blocked], failed: false }
    })
    const publish = vi.fn(() => controller.abort())
    expect(await client.search("epics blocked", { ...ctx, signal: controller.signal }, publish)).toEqual([])
    expect(publish).toHaveBeenCalledWith(expect.objectContaining({ targets: [blocked] }))
    expect(started).not.toContain(sources.at(-1)!.id)
  })

  it("finishes a stalled search within one overall deadline and reports outstanding sources as failed", async () => {
    useSearchClock()
    const { client } = setup(sources)
    vi.mocked(postJson).mockImplementation(() => new Promise(() => {}))
    const failed = new Set<string>()
    const result = client.search("blocked", ctx, (batch) => {
      if (batch.failed) failed.add(batch.source)
    })
    await vi.advanceTimersByTimeAsync(6000)
    expect(failed).toEqual(new Set(sources.map((source) => source.id)))
    expect(await result).toEqual([])
  })

  it("round trips server slug anchors under the app prefix and rejects unsafe routes", async () => {
    const owner = "core.slugs"
    const { client, manifest } = setup([{ ...books, id: owner, plugin: "core", local: false, owns: ["slug:WF"], routes: [] }])
    const workflow = { ...row, id: keys.slug("WF", 9), owner, url: "/jobs/4?tab=workflows#workflow-9" }
    vi.mocked(postJson).mockResolvedValueOnce({ targets: [workflow], failed: false, scope: manifest.scope })
    const [saved] = await client.resolve([workflow.id], ctx)
    expect(withRoutePrefix(saved.url, "/app-shell")).toBe("/app-shell/jobs/4?tab=workflows#workflow-9")
    for (const url of [
      "//outside",
      "/api/jobs",
      "/s/WF-9",
      "/jobs/../admin",
      "/jobs/4#x#y",
      "/achievements",
      "/service-worker.js",
      "/metrics",
      "/setup",
      "/repositories/4/memberships",
      "/app-shell/Setup/?step=2",
      "/Repositories/4/Memberships/#members"
    ]) {
      vi.mocked(postJson).mockResolvedValueOnce({ targets: [{ ...workflow, url }], failed: false, scope: manifest.scope })
      expect(await client.resolve([workflow.id], ctx)).toEqual([])
    }
  })

  it("keeps structured text and a final query link only for the declared route and exact input", async () => {
    const query = "books & ?ä=+"
    const more = { ...row, id: keys.entity("library.book", 2), url: "/find", viewAll: true, deepLink: "/find?query=books+%26+%3F%C3%A4%3D%2B" }
    const match = { ...row, excerpt: "books", excerptParts: [{ text: "books", highlight: true }] }
    const { client } = setup([{ ...books, routes: [...books.routes, "/find"], queryRoute: "/find" }])
    install({
      search: () => [
        { ...more, deepLink: more.deepLink + "&next=other" },
        { ...more, deepLink: "/find?query=other" },
        { ...more, url: row.url, deepLink: more.deepLink.replace("/find", row.url) },
        { ...match, excerpt: "unrelated" },
        more,
        match
      ],
      resolve: () => [more]
    })
    expect(await client.search(query, ctx)).toEqual([match, more])
    expect(await client.resolve([more.id], ctx)).toEqual([])
  })

  it("keeps identities independent of display names and scopes", () => {
    expect(keys.folder("jobs", "blocked", "repo.2")).toBe("folder:jobs:repo.2:builtin:blocked")
    expect(keys.personalFolder("jobs", 3)).toBe("folder:jobs:global:personal:3")
    expect(keys.page("runs", "job.1")).toBe("page:runs:job.1")
    expect(keys.slug("book", 1)).toBe("slug:BOOK:1")
    expect(keys.repository(2)).toBe("repository:2")
    expect(tabs(setup([]).manifest).map((tab) => tab.id)).toEqual(["all", "navigation", "epics", "jobs", "chats"])
  })

  it("supports repeated registration, stale teardown, local filters and resolution", async () => {
    const { client } = setup()
    const provider = { search: () => [row], resolve: () => [row] }
    const unload = install(provider)
    expect(await client.search("b", ctx)).toEqual([])
    expect(await client.search("12", ctx)).toEqual([])
    expect(await client.search("book", { ...ctx, category: "jobs" })).toEqual([])
    expect(await client.search("book", ctx)).toEqual([row])
    unload()
    expect(await client.resolve([row.id], ctx)).toEqual([])
    install(provider)
    unload()
    expect(await client.resolve(["unknown", row.id], ctx)).toEqual([row])
  })

  it("publishes independently while a server provider hangs, then bounds its lifetime", async () => {
    vi.useFakeTimers()
    const { client } = setup([{ ...books, local: false, id: "remote.index", owns: [] }, books])
    vi.mocked(postJson).mockReturnValueOnce(new Promise(() => {}))
    install({ search: () => [row], resolve: () => [] })
    const publish = vi.fn()
    const result = client.search("book", ctx, publish)
    await vi.advanceTimersByTimeAsync(0)
    expect(publish).toHaveBeenCalledWith(expect.objectContaining({ targets: [row] }))
    await vi.advanceTimersByTimeAsync(1600)
    expect(await result).toEqual([row])
    expect(publish).toHaveBeenCalledWith(expect.objectContaining({ source: "remote.index", failed: true }))
  })

  it("only resolves server-owned tab selections with a single matching record ID", async () => {
    const { client } = setup([{ ...books, local: false, indexed: true, resolveOnly: true, routes: [] }])
    expect(await client.search("book", ctx)).toEqual([])
    expect(postJson).not.toHaveBeenCalled()
    const match = { ...row, url: "/repositories/7/plugin/books?book_id=1" }
    vi.mocked(postJson).mockResolvedValueOnce({
      scope: "user-a",
      failed: false,
      targets: [match, { ...row, url: match.url + "&other=1" }, { ...row, url: match.url + "2" }, { ...row, url: "/admin?book_id=1" }]
    })
    expect(await client.resolve([row.id], ctx)).toEqual([match])
  })

  it("matches whole route segments with exact queries and ignores malformed templates", async () => {
    const routes = ["/shelves/:id/books/:id?view=full", "/items/:id:id", "/items/pre:id", "/items/:id.json", "/find?q=:id"]
    const { client } = setup([{ ...books, routes }])
    const urls = [
      "/shelves/2/books/a-1?view=full",
      "/shelves/2/books/a-1?view=other",
      "/shelves//books/1?view=full",
      "/items/12",
      "/items/pre1",
      "/items/1.json",
      "/find?q=1"
    ]
    install({ search: () => urls.map((url) => ({ ...row, url })), resolve: () => [] })
    expect(await client.search("book", ctx)).toEqual([{ ...row, url: urls[0] }])
  })

  it("accepts only a single numeric smart folder parameter on declared folder routes", async () => {
    const { client } = setup([{ ...books, routes: ["/books/:id?smart_folder_id=:folder_id"] }])
    const urls = ["12", "0", "abc", "12&action=edit", "12&smart_folder_id=3"].map((id) => `/books/1?smart_folder_id=${id}`)
    install({ search: () => urls.map((url) => ({ ...row, url })), resolve: () => [] })
    expect(await client.search("book", ctx)).toEqual([{ ...row, url: urls[0] }])
  })

  it("skips unsafe patterns before evaluating a query and keeps matching providers", async () => {
    const unsafe = { ...books, id: "remote.bad", local: false, owns: [], pattern: "^(a+)+$" }
    const { client } = setup([unsafe, { ...books, pattern: "^a[0-9]+$" }])
    install({ search: () => [row], resolve: () => [] })
    vi.mocked(postJson).mockResolvedValueOnce({ targets: [row], failed: false, scope: "user-a" })
    expect(await client.search("aaaa", ctx)).toEqual([])
    expect(await client.search("a12", ctx)).toEqual([row])
  })

  it("publishes a fast remote owner while another resolution is pending", async () => {
    const slow = { ...books, id: "remote.slow", local: false, owns: ["entity:remote.slow"] }
    const { client, manifest } = setup([slow, { ...books, local: false }])
    let release!: () => void
    const pending = new Promise((resolve) => {
      release = () => resolve({ targets: [], scope: manifest.scope, failed: true })
    })
    vi.mocked(postJson)
      .mockReturnValueOnce(pending)
      .mockResolvedValueOnce({ targets: [row], scope: manifest.scope, failed: false })
    const publish = vi.fn()
    const result = client.resolve(["entity:remote.slow:1", row.id], ctx, publish)
    await vi.waitFor(() => expect(publish).toHaveBeenCalledWith(expect.objectContaining({ targets: [row] })))
    release()
    expect(await result).toEqual([row])
  })

  it("does not accept a late server response across scope changes", async () => {
    const { client, manifest } = setup([{ ...books, local: false }])
    vi.mocked(postJson).mockResolvedValueOnce({ targets: [row], failed: false, scope: manifest.scope })
    const publish = vi.fn()
    const result = client.resolve([row.id], ctx, publish)
    manifest.scope = "user-b"
    expect(await result).toEqual([])
    expect(publish).not.toHaveBeenCalled()
  })

  it("restores saved order across local and remote batches and rejects stale manifests", async () => {
    const server = { ...books, id: "archive.items", local: false, owns: ["entity:archive.item"], anchorParam: "message_id" }
    const { client, manifest, stale } = setup([books, server])
    const item = { ...row, id: keys.entity("archive.item", 2), owner: server.id, deepLink: "/books/1?message_id=3" }
    const second = { ...row, id: keys.entity("library.book", 2), url: "/books/2" }
    install({ search: () => [row], resolve: () => [second, row] })
    vi.mocked(postJson).mockResolvedValueOnce({ targets: [item], failed: false, scope: manifest.scope })
    expect(await client.resolve([row.id, item.id, second.id], ctx)).toEqual([row, item, second])
    vi.mocked(postJson).mockResolvedValueOnce({ targets: [item], failed: false, scope: "changed" })
    expect(await client.resolve([item.id], ctx)).toEqual([])
    expect(stale).toHaveBeenCalled()
    expect(await client.resolve([row.id], ctx)).toEqual([])
  })

  it("rejects mismatched routes, forged owners, foreign anchors and cancelled work", async () => {
    const { client } = setup()
    install({
      search: () => [
        { ...row, owner: "other" },
        { ...row, url: "/settings" },
        { ...row, deepLink: "//elsewhere" },
        { ...row, url: "/books/.." }
      ],
      resolve: () => []
    })
    expect(await client.search("book", ctx)).toEqual([])
    const controller = new AbortController()
    const result = client.search("book", { ...ctx, signal: controller.signal })
    controller.abort()
    expect(await result).toEqual([])
  })

  it("reports the providers a query reaches and lets callers narrow them", async () => {
    const remote = { ...books, id: "remote.index", local: false, owns: [], pattern: undefined }
    const { client } = setup([books, remote])
    expect(client.eligible("book", "all").map((entry) => entry.id)).toEqual(["library.books", "remote.index"])
    expect(client.eligible("b", "all").map((entry) => entry.id)).toEqual([])
    expect(client.eligible("book", "chats")).toEqual([])
    expect(client.eligible("book", "all", (entry) => Boolean(entry.local)).map((entry) => entry.id)).toEqual(["library.books"])
    install({ search: () => [row], resolve: () => [] })
    const publish = vi.fn()
    await client.search("book", ctx, publish, (entry) => Boolean(entry.local))
    expect(publish).toHaveBeenCalledTimes(1)
    expect(postJson).not.toHaveBeenCalled()
  })

  it("accepts a provider's advanced search link only inside its own routes", async () => {
    const remote = { ...books, id: "remote.index", local: false, owns: ["entity:remote.index"], routes: ["/search", "/books/:id"], pattern: undefined }
    const { client } = setup([remote])
    const publish = vi.fn()
    vi.mocked(postJson).mockResolvedValueOnce({
      targets: [],
      failed: false,
      scope: "user-a",
      advancedSearch: { url: "/search?q=book%20club", title: "All matches" }
    })
    await client.search("book", ctx, publish)
    expect(publish).toHaveBeenLastCalledWith(expect.objectContaining({ advanced: { url: "/search?q=book%20club", title: "All matches" } }))
    for (const url of ["/admin/queue", "//evil.example/search", "/search?q=a?b", "/api/search", "javascript:alert(1)"]) {
      publish.mockClear()
      vi.mocked(postJson).mockResolvedValueOnce({ targets: [], failed: false, scope: "user-a", advancedSearch: { url } })
      await client.search("book", ctx, publish)
      expect(publish.mock.calls[0][0].advanced).toBeUndefined()
    }
  })

  it("lets a local provider supply an advanced search link", async () => {
    const { client } = setup()
    install({ search: () => [row], resolve: () => [], advancedSearch: (query) => ({ url: "/books/9", title: `More ${query}` }) })
    const publish = vi.fn()
    await client.search("book", ctx, publish)
    expect(publish).toHaveBeenCalledWith(expect.objectContaining({ advanced: { url: "/books/9", title: "More book" } }))
  })
})
