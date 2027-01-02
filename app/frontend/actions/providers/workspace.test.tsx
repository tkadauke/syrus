import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { useLayoutEffect, useState } from "react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { getJson, patchJson, postJson } from "../../api/client"
import { ShortcutPreference } from "../../components/goto/shortcutPreference"
import { GoToDialog } from "../../components/goto/GoToDialog"
import { ShortcutsProvider } from "../../contexts/ShortcutsContext"
import { ThemeProvider } from "../../contexts/ThemeContext"
import { NavigationClient } from "../../navigation/client"
import type { Manifest, Target } from "../../navigation/types"
import { ActionScope, useActionContext } from "../ActionScope"
import { actionHarness } from "../testing"
import { WorkspaceOwner } from "../workspace/WorkspaceOwner"

vi.mock("../../api/client", async (original) => ({
  ...(await original<typeof import("../../api/client")>()),
  postJson: vi.fn(),
  patchJson: vi.fn(),
  getJson: vi.fn()
}))

// Search each public label independently so unrelated providers cannot fill the result window.
const inventory = [
  [1, "workspace", "sidebar", "Toggle sidebar"],
  [2, "workspace", "scheme", "Toggle color scheme"],
  [3, "workspace", "fullscreen", "Toggle full screen"],
  [4, "workspace", "help", "Show keyboard shortcuts"],
  [5, "workspace", "customize", "Customize shortcuts"],
  [6, "workspace", "bug", "Report a bug"],
  [9, "workspace", "everywhere", "Search everywhere"],
  [10, "navigation", "favorites", "Edit favorites"],
  [11, "workspace", "theme", "Switch theme"],
  [12, "workspace", "signOut", "Sign out"],
  [13, "navigation", "add", "Add to favorites"],
  [14, "navigation", "remove", "Remove from favorites"],
  [15, "navigation", "reorder", "Reorder favorites"],
  [16, "navigation", "preferences", "Change shortcut preferences"],
  [17, "navigation", "copy", "Copy link"],
  [18, "navigation", "newTab", "Open in new tab"],
  [703, "scopedSearch", "code", "Search repository code"],
  [704, "scopedSearch", "chats", "Search chats"],
  [705, "scopedSearch", "jobs", "Search jobs"],
  [706, "scopedSearch", "docs", "Search Syrus docs"],
  [708, "scopedSearch", "proposals", "Search proposals"]
] as const

const manifest: Manifest = {
  scope: "user",
  tabs: [],
  providers: [{ id: "core.books", plugin: "core", categories: ["navigation"], minQueryLength: 20, order: 0, owns: ["entity:book"], routes: ["/books/:id"] }]
}
function book(id: number): Target {
  return { id: "entity:book:" + id, owner: "core.books", category: "navigation", title: "Book " + id, url: "/books/" + id }
}
const choices = {
  code: { type: "repository", id: "8", revision: "org/books", label: "org/books" },
  proposals: { type: "chat", id: "2", revision: "1", label: "Design" }
}
async function setup() {
  const fixture = actionHarness({ source: "browser", commands: () => [] })
  const client = new NavigationClient(() => manifest, vi.fn())
  const actions = { sidebar: vi.fn(), bug: vi.fn(), go: vi.fn(), signOut: vi.fn(async () => true) }
  const favorites = [book(1), book(2)]
  const available = [book(1), book(2), book(3)]
  const searchKeys = new Set(["chats", "docs", "jobs", "code", "proposals"])
  const answer = (targets: Target[]) => ({ scope: "user", targets, failed: false })
  vi.mocked(postJson).mockImplementation(async (path, input) => {
    const body = input as { ids: string[]; id: string; command: keyof typeof choices; navigation_route?: string }
    if (path.endsWith("/discover")) return { rows: [...searchKeys].map((key) => ({ key })), failed: false }
    if (path.endsWith("/lookup")) return { rows: [choices[body.command]], failed: false }
    if (path.endsWith("/resolve"))
      return answer(available.filter((item) => (body.navigation_route ? item.url === body.navigation_route : body.ids.includes(item.id))))
    if (path.endsWith("/code")) return { coverage: { skipped_large_files: 0 }, results: [{ path: "lib/book.rb", line: 4, text: "class Book" }] }
    if (path.endsWith("/docs")) return { results: [{ title: "Getting started", heading: "Setup", snippet: "Install the app" }] }
    if (path.endsWith("/add")) favorites.push(available.find((row) => row.id === body.id)!)
    if (path.endsWith("/remove"))
      favorites.splice(
        favorites.findIndex((row) => row.id === body.id),
        1
      )
    return { ...answer(favorites.map((item, index) => ({ ...item, position: index + 1 }))), revision: favorites.map((item) => item.id).join(",") }
  })
  vi.mocked(getJson).mockResolvedValue({ proposals: [{ title: "Add bookmarks", slug: "bookmarks" }] })
  vi.mocked(patchJson).mockResolvedValue({ theme: "dark" })
  const cache = new QueryClient()
  function Host() {
    const [open, setOpen] = useState(false)
    const location = useLocation()
    const store = useActionContext()!
    const [enabled, setEnabled] = useState(true)
    useLayoutEffect(() => {
      const { account, route, plugins, accessVersion } = store.snapshot()
      fixture.context.update({ account, route, plugins, accessVersion })
      let unpublish: (() => void) | undefined
      const sync = () => {
        unpublish?.()
        const { current, selection, focus } = store.snapshot()
        unpublish = fixture.context.publish({ current, selection, focus })
      }
      sync()
      const off = store.subscribe(sync)
      return () => {
        off()
        unpublish?.()
      }
    }, [store])
    return (
      <>
        <output>{location.pathname + location.search}</output>
        <ShortcutPreference.Provider value={{ enabled, saving: false, failed: false, toggle: () => setEnabled((value) => !value), reconcile: setEnabled }}>
          <WorkspaceOwner prefix="" {...actions} />
        </ShortcutPreference.Provider>
        <GoToDialog
          client={client}
          persistFavorites
          open={open}
          openForEdit={() => setOpen(true)}
          onClose={() => setOpen(false)}
          navigate={vi.fn()}
          manifest={manifest}
          targets={available}
          prefix=""
        />
      </>
    )
  }
  const view = render(
    <QueryClientProvider client={cache}>
      <MemoryRouter initialEntries={["/books/1"]}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: {} }}>
          <ShortcutsProvider>
            <ThemeProvider theme="light">
              <Host />
            </ThemeProvider>
          </ShortcutsProvider>
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
  onTestFinished(() => {
    view.unmount()
    client.dispose()
    fixture.dispose()
    cache.clear()
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })
  async function find(key: string) {
    const entry = inventory.find(([, , name]) => name === key.replace(/Current$/, ""))
    if (!entry) throw new Error("Unknown workspace action " + key)
    const [, provider, , label] = entry
    return (await fixture.search(label)).find((row) => row.id === `core.${provider}.${key}`)
  }
  async function row(key: string) {
    const result = await find(key)
    expect(result, key).toBeDefined()
    return result!
  }
  async function run(key: string, query = "") {
    const item = await row(key)
    const choice = item.target === "explicit" ? (await fixture.client.lookup(item, query, fixture.signal))[0] : undefined
    const task = fixture.client.prepare(item, undefined, choice)!
    return act(async () => await task.execute())
  }
  await waitFor(async () => expect(await find("removeCurrent")).toBeDefined())
  return { ...fixture, actions, find, row, run, available, favorites, searchKeys }
}

it("discovers the signed-in inventory through the owning modules and hides denied searches", async () => {
  const { find, row, search, searchKeys, context } = await setup()
  for (const [id, , key, label] of inventory) {
    const item = await row(key)
    expect(item.label).toBe(label)
    expect(item.inventory, label).toContain(id)
  }
  searchKeys.delete("code")
  expect(await find("code")).toBeUndefined()
  context.update({ ...context.snapshot(), account: 0 })
  expect(await search()).toEqual([])
})

it("never substitutes the page when a different destination has been published", async () => {
  const { context, find } = await setup()
  const release = context.publish({ current: { type: "destination", id: book(2).id, revision: book(2).owner } })
  expect(await find("newTabCurrent")).toBeUndefined()
  release()
  expect(await find("newTabCurrent")).toBeDefined()
})

it("uses the shell, shows help and preferences, and requires confirmation before logout", async () => {
  const { actions, client, row, run } = await setup()
  await run("sidebar")
  await run("bug")
  await run("everywhere")
  expect(actions.sidebar).toHaveBeenCalled()
  expect(actions.go).toHaveBeenCalled()
  expect(actions.bug).toHaveBeenCalled()
  await run("scheme")
  expect(document.documentElement).toHaveClass("dark")
  await run("help")
  expect(screen.getByRole("dialog")).toHaveAccessibleName(/keyboard shortcuts/i)
  fireEvent.keyDown(document, { key: "Escape" })
  await run("customize")
  expect(screen.getByRole("button", { name: /turn off go to shortcuts/i })).toBeEnabled()
  const logout = client.prepare(await row("signOut"))!
  await logout.execute()
  expect(actions.signOut).not.toHaveBeenCalled()
  await logout.execute(true)
  expect(actions.signOut).toHaveBeenCalled()
  await run("theme")
  expect(screen.getByText("/settings/themes")).toBeInTheDocument()
})

it("opens the favorite editor and keeps preference changes in the shortcut owner", async () => {
  const { run } = await setup()
  await run("preferences", "Book 2")
  fireEvent.click(screen.getByRole("button", { name: /turn off go to shortcuts/i }))
  expect(screen.getByRole("button", { name: /turn on go to shortcuts/i })).toBeEnabled()
  fireEvent.keyDown(document, { key: "Escape" })
  await run("favorites")
  expect(await screen.findByRole("button", { name: /move book 1 down/i })).toBeEnabled()
})

it("retires sign-out confirmation when the account changes", async () => {
  const { client, context, row, actions } = await setup()
  const logout = client.prepare(await row("signOut"))!
  context.update({ ...context.snapshot(), account: 2 })
  expect(await logout.execute(true)).toBeUndefined()
  expect(actions.signOut).not.toHaveBeenCalled()
})

it("blocks unavailable browser features and toggles full screen when supported", async () => {
  const { row, run } = await setup()
  expect((await row("fullscreen")).disabled).toBeTruthy()
  const request = vi.fn()
  Object.defineProperty(document, "fullscreenEnabled", { value: true, configurable: true })
  Object.defineProperty(document.documentElement, "requestFullscreen", { value: request, configurable: true })
  onTestFinished(() => {
    Reflect.deleteProperty(document, "fullscreenEnabled")
    Reflect.deleteProperty(document.documentElement, "requestFullscreen")
  })
  await run("fullscreen")
  expect(request).toHaveBeenCalled()
})

it("resolves the exact choice again, refuses changed links, and keeps favorites scoped", async () => {
  const { client, row, run, signal, available, favorites } = await setup()
  const open = vi.spyOn(window, "open").mockReturnValue(null)
  expect((await row("newTabCurrent")).target).toBe("current")
  await run("newTabCurrent")
  expect(open).toHaveBeenCalledWith("/books/1", "_blank", "noopener,noreferrer")
  const copy = vi.fn()
  vi.stubGlobal("navigator", { ...navigator, clipboard: { writeText: copy } })
  await run("copy", "Book 2")
  expect(copy).toHaveBeenCalledWith(location.origin + "/books/2")
  const item = await row("newTab")
  const [choice] = await client.lookup(item, "Book 3", signal)
  const task = client.prepare(item, undefined, choice)!
  available[2] = { ...book(3), url: "/books/4" }
  expect(await task.execute()).toMatchObject({ status: "cancelled" })
  expect(open).not.toHaveBeenCalledWith("/books/4", expect.anything(), expect.anything())
  available[2] = book(3)
  await run("add", "Book 3")
  expect(favorites).toContainEqual(book(3))
  await run("removeCurrent")
  expect(favorites).not.toContainEqual(book(1))
  await run("reorder", "Book 3")
  expect(await screen.findByRole("button", { name: /move book 3 up/i })).toBeEnabled()
})

it.each([
  ["code", "class Book"],
  ["docs", "Install the app"],
  ["proposals", "Add bookmarks"]
])("shows scoped %s matches and clears them on cancellation", async (key, text) => {
  const { run } = await setup()
  await run(key)
  const input = screen.getByRole("textbox", { name: /search/i })
  fireEvent.change(input, { target: { value: "books" } })
  fireEvent.click(screen.getByRole("button", { name: "Search" }))
  expect(await screen.findByText(text)).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Close" })).toBeEnabled()
  fireEvent.keyDown(document, { key: "Escape" })
  expect(screen.queryByText(text)).not.toBeInTheDocument()
})

it.each(["jobs", "chats"])("hands %s queries to the scoped filter screen", async (key) => {
  const { run } = await setup()
  await run(key)
  fireEvent.change(screen.getByRole("textbox", { name: /search/i }), { target: { value: "fish & chips" } })
  fireEvent.click(screen.getByRole("button", { name: "Search" }))
  if (key === "chats") expect(await screen.findByText("/chats/search?q=fish+%26+chips")).toBeInTheDocument()
  else {
    const path = (await screen.findByText(/^\/dashboard\/jobs\?q=/)).textContent!
    expect(JSON.parse(atob(path.split("=")[1]))).toEqual({ and: [{ field: "search", op: "contains", value: "fish & chips" }] })
  }
})
