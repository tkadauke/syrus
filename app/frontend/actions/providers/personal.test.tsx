import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ComponentProps } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { jsonResponse } from "../../testSupport"
import { ActionScope, useActionContext } from "../ActionScope"
import { PersonalActions } from "../PersonalActions"
import { actionHarness } from "../testing"
import type { ActionContext } from "../context"
import type { Choice } from "../types"
import personal from "./personal"

afterEach(() => vi.restoreAllMocks())

const theme = { id: 7, action_revision: "r7", name: "Dawn", slug: "dawn", tokens: { light: { brand: "#123456" }, dark: { brand: "#abcdef" } } }
const current = { type: "theme", id: "7", revision: "r7" }
const membership = { type: "membership", id: "4/12", revision: "v/member", label: "Design · Pat · Member → Owner" }

function setup(props: ComponentProps<typeof PersonalActions>, choice?: Choice) {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const cache = new QueryClient()
  let store!: ActionContext
  function Panel() {
    store = useActionContext()!
    return <PersonalActions {...props} />
  }
  render(
    <MemoryRouter>
      <QueryClientProvider client={cache}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: [] } }}>
          <Panel />
        </ActionScope>
      </QueryClientProvider>
    </MemoryRouter>
  )
  const { focus, current } = store.snapshot()
  harness.context.publish({ focus, current })
  const writes: { url: string; method: string; body: unknown }[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    if (url === "/api/v1/app/browser_errors") return jsonResponse({})
    if (url.endsWith("/discover")) return jsonResponse({ rows: personal.commands(store.snapshot()).map(({ key }) => ({ key })) })
    if (url.endsWith("/lookup")) return jsonResponse({ rows: choice ? [choice] : [] })
    if (init?.method && init.method !== "GET") {
      writes.push({ url, method: init.method, body: init.body ? JSON.parse(String(init.body)) : undefined })
      return jsonResponse({})
    }
    return jsonResponse({
      theme,
      themes: [theme, { ...theme, id: 8, name: "Dusk", action_revision: "r8" }],
      tags: [{ id: 3, name: "Priority" }],
      palette: [{ label: "Blue", key: "blue" }],
      team: { name: "Design" },
      unread_count: 3,
      notifications: []
    })
  })
  async function prepare(id: number) {
    const row = (await harness.search()).find((item) => item.inventory.includes(id))!
    const selected = row.target === "explicit" ? (await harness.client.lookup(row, "", harness.signal))[0] : undefined
    return harness.client.prepare(row, undefined, selected)!
  }
  return { ...harness, writes, prepare, cache }
}

it.each([
  ["inbox", [510, 511, 512]],
  ["theme_editor", [513, 514, 515, 516, 517, 518]],
  ["team_manager", [519, 520, 521, 522, 523, 524]],
  ["tag_manager", [525, 526, 527]]
] as const)("discovers the inventory in %s through the core loader", async (surface, ids) => {
  const { search, context } = setup({ surface })
  expect((await search()).flatMap((row) => row.inventory)).toEqual(ids)
  context.publish({ focus: { type: "unrelated", id: "other", revision: "1" } })
  expect(await search()).toEqual([])
})

it.each([
  [510, "inbox", undefined, "POST", "notifications/mark_all_read"],
  [511, "inbox", { type: "notification", id: "8", revision: "n", label: "Build" }, "PATCH", "notifications/8/mark_read"],
  [515, "theme_editor", { ...current, label: "Dawn" }, "DELETE", "themes/7"],
  [521, "team_manager", { type: "team", id: "4", revision: "r", label: "Design" }, "DELETE", "teams/4"],
  [523, "team_manager", membership, "PATCH", "teams/4/memberships/12"],
  [524, "team_manager", membership, "DELETE", "teams/4/memberships/12"],
  [527, "tag_manager", { type: "tag", id: "3", revision: "r", label: "Priority" }, "DELETE", "tags/3"]
] as const)("executes %i only against its reviewed account and target", async (id, surface, choice, method, path) => {
  const { prepare, writes } = setup({ surface }, choice)
  const review = await prepare(id)
  if (id !== 511) {
    expect(await review.execute()).toBeUndefined()
    expect(writes).toEqual([])
  }
  expect((await review.execute(true))?.status).toBe("completed")
  expect(writes).toMatchObject([
    { method, url: "/api/v1/app/" + path + "?action_account=1" + (choice ? "&action_revision=" + encodeURIComponent(choice.revision) : "") }
  ])
  if (id === 523) expect(writes[0].body).toEqual({ role: "owner" })
})

it("refreshes the inbox without marking anything read", async () => {
  const { prepare, cache, writes } = setup({ surface: "inbox" })
  await (await prepare(512)).execute()
  expect(cache.getQueryData(["notifications"])).toMatchObject({ unread_count: 3 })
  expect(writes).toEqual([])
})

it.each([
  [513, "theme_editor", undefined, { source_id: 7, theme: { name: "Ocean" } }],
  [517, "theme_editor", { ...current, label: "Dawn" }, { source_id: 7, theme: { name: "Ocean" } }],
  [519, "team_manager", undefined, { team: { name: "Ocean" } }],
  [520, "team_manager", { type: "team", id: "4", revision: "r", label: "Design" }, { team: { name: "Ocean" } }],
  [522, "team_manager", { type: "team", id: "4", revision: "r", label: "Design" }, { email: "pat@example.org", role: "member" }],
  [525, "tag_manager", undefined, { tag: { name: "Ocean", color: "blue" } }],
  [526, "tag_manager", { type: "tag", id: "3", revision: "r", label: "Priority" }, { tag: { name: "Ocean" } }]
] as const)("previews %i, cancels cleanly and applies the form values", async (id, surface, choice, expected) => {
  const { prepare, writes } = setup({ surface }, choice)
  for (const cancel of [true, false]) {
    const action = await prepare(id)
    let pending!: ReturnType<typeof action.execute>
    await act(async () => {
      pending = action.execute()
    })
    const dialog = within(await screen.findByRole("dialog"))
    fireEvent.change(dialog.getByRole("textbox"), { target: { value: id === 522 ? "pat@example.org" : "Ocean" } })
    expect(writes).toEqual([])
    fireEvent.click(dialog.getByRole("button", { name: cancel ? "Back" : "Apply" }))
    expect((await pending)?.status).toBe(cancel ? "cancelled" : "completed")
    expect(screen.queryByRole("dialog")).toBeNull()
  }
  expect(writes).toMatchObject([{ body: expected }])
})

it("reorders the full custom list with the original revisions", async () => {
  const { prepare, writes } = setup({ surface: "theme_editor" })
  const action = await prepare(516)
  let pending!: ReturnType<typeof action.execute>
  await act(async () => {
    pending = action.execute()
  })
  fireEvent.click(await screen.findByRole("button", { name: "Move Dawn down" }))
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  await pending
  expect(writes[0].body).toEqual({
    ids: [8, 7],
    action_order: [
      ["7", "r7"],
      ["8", "r8"]
    ]
  })
})

it("hands the current theme to its editor and drops an export after a context change", async () => {
  const editTheme = vi.fn()
  const { prepare, context } = setup({ surface: "theme_editor", current, editTheme })
  expect((await (await prepare(514)).execute())?.status).toBe("handoff")
  expect(editTheme).toHaveBeenCalledWith(theme)
  const download = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  const stale = await prepare(518)
  context.publish({ current: { ...current, id: "9" } })
  expect(await stale.execute()).toBeUndefined()
  expect(download).not.toHaveBeenCalled()
})

it("exports saved tokens without account or record metadata", async () => {
  const { prepare } = setup({ surface: "theme_editor", current })
  const download = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  const create = vi.fn(() => "blob:download")
  vi.stubGlobal(
    "URL",
    class extends URL {
      static createObjectURL = create
      static revokeObjectURL = vi.fn()
    }
  )
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  await (await prepare(518)).execute()
  expect(download.mock.instances[0]).toMatchObject({ download: "dawn.json" })
  const blob = vi.mocked(URL.createObjectURL).mock.calls[0][0] as Blob
  expect(JSON.parse(await new Response(blob.stream()).text())).toEqual({ name: theme.name, tokens: theme.tokens })
})

it("shows the team and role transition before confirmation and lets the user go back", async () => {
  const { writes } = setup({ surface: "team_manager" }, membership)
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  fireEvent.click(await screen.findByRole("button", { name: /Change role/ }))
  fireEvent.click(await screen.findByRole("button", { name: membership.label }))
  const dialog = within(screen.getByRole("dialog"))
  expect(dialog.getByText(membership.label)).toBeVisible()
  fireEvent.click(dialog.getByRole("button", { name: "Back" }))
  expect(writes).toEqual([])
  fireEvent.click(await screen.findByRole("button", { name: membership.label }))
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }))
  await waitFor(() => expect(writes).toMatchObject([{ method: "PATCH", body: { role: "owner" } }]))
  expect(await screen.findByRole("status")).toHaveTextContent("Completed · Change role")
})

it("returns to the local menu when a duplicate preview is cancelled", async () => {
  const { writes } = setup({ surface: "theme_editor", current, currentName: theme.name })
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  fireEvent.click(await screen.findByRole("button", { name: /Duplicate theme.*Dawn/ }))
  expect(await screen.findByRole("combobox", { name: "Base theme" })).toHaveValue("7")
  fireEvent.keyDown(document, { key: "Escape" })
  expect(await screen.findByRole("button", { name: /Duplicate theme.*Dawn/ })).toBeVisible()
  expect(writes).toEqual([])
})

it("recovers inbox commands on first open after two missed discovery responses", async () => {
  setup({ surface: "inbox" })
  vi.mocked(window.fetch)
    .mockResolvedValueOnce(jsonResponse({ rows: [] }))
    .mockResolvedValueOnce(jsonResponse({ rows: [] }))
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  expect(await screen.findByRole("button", { name: /Refresh inbox/ })).toBeEnabled()
  expect(screen.getByRole("button", { name: /Mark all read/ })).toBeEnabled()
  expect(screen.getByRole("button", { name: /Mark notification read/ })).toBeEnabled()
})

it("retries unavailable inbox discovery inside the dialog without invoking a command", async () => {
  const { writes } = setup({ surface: "inbox" })
  const fetch = vi.mocked(window.fetch)
  const available = fetch.getMockImplementation()!
  fetch.mockImplementation(async (input, init) => (String(input).endsWith("/discover") ? jsonResponse({ rows: [] }) : available(input, init)))
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  const dialog = within(await screen.findByRole("dialog", { name: "Actions" }))
  expect(await dialog.findByRole("alert")).toBeVisible()
  fetch.mockImplementation(available)
  fireEvent.click(dialog.getByRole("button", { name: "Retry" }))
  expect(await dialog.findByRole("button", { name: /Refresh inbox/ })).toBeEnabled()
  expect(writes).toEqual([])
  expect(screen.queryByRole("status")).toBeNull()
})

it.each([
  ["inbox", /Refresh inbox/],
  ["theme_editor", /Create theme/],
  ["team_manager", /Create team/],
  ["tag_manager", /New tag/]
] as const)("recovers failed %s discovery without reopening or executing", async (surface, label) => {
  const { writes } = setup({ surface })
  vi.mocked(window.fetch).mockResolvedValueOnce(jsonResponse({ failed: true, rows: [] }))
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  const dialog = within(screen.getByRole("dialog"))
  expect(await dialog.findByRole("alert")).toBeVisible()
  fireEvent.click(dialog.getByRole("button", { name: "Retry" }))
  expect(await dialog.findByRole("button", { name: label })).toBeEnabled()
  expect(writes).toEqual([])
})

it("keeps a slow first discovery and target lookup alive past the palette deadlines", async () => {
  setup({ surface: "theme_editor", current, currentName: theme.name }, { ...current, label: "Ocean", id: "8" })
  // Model a cold server taking ten seconds without sleeping in the test.
  vi.spyOn(AbortSignal, "timeout").mockImplementation((ms) => (ms <= 10000 ? AbortSignal.abort() : new AbortController().signal))
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  fireEvent.click(await screen.findByRole("button", { name: /Duplicate theme.*Choose theme/ }))
  expect(await screen.findByRole("button", { name: "Ocean" })).toBeEnabled()
})

it("retries a failed picker with its query intact and distinguishes a real empty response", async () => {
  const { writes } = setup({ surface: "tag_manager" }, { type: "tag", id: "3", revision: "r3", label: "Priority" })
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  fireEvent.click(await screen.findByRole("button", { name: /Rename tag/ }))
  const input = await screen.findByRole("textbox")
  expect(await screen.findByRole("button", { name: "Priority" })).toBeVisible()
  vi.mocked(window.fetch).mockResolvedValueOnce(jsonResponse({ failed: true, rows: [] }))
  fireEvent.change(input, { target: { value: "Pri" } })
  expect(await screen.findByRole("alert")).toBeVisible()
  expect(screen.queryByText(/No matching/)).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Retry" }))
  expect(await screen.findByRole("button", { name: "Priority" })).toBeVisible()
  expect(input).toHaveValue("Pri")
  vi.mocked(window.fetch).mockResolvedValueOnce(jsonResponse({ rows: [] }))
  fireEvent.change(input, { target: { value: "missing" } })
  expect(await screen.findByText(/No matching/)).toBeVisible()
  expect(screen.queryByRole("button", { name: "Retry" })).toBeNull()
  expect(writes).toEqual([])
})
