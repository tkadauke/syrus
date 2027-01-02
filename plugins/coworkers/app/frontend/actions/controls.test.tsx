import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, vi, onTestFinished } from "vitest"
import { ActionScope } from "@app/actions/ActionScope"
import { actionHarness, scope } from "@app/actions/testing"
import "@app/builtInPluginContributions"
import { CoworkerActions } from "../routes/CoworkerActions"
import provider from "./controls"

const roster = { ...scope, route: "/coworkers" }
const target = { type: "coworkers.coworker", id: "9", revision: "older", label: "@river" }
function setup(choices = [target]) {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  harness.context.update(roster)
  const writes: string[] = []
  const keys = provider.commands({ ...roster, selection: [] }).map((command) => ({ key: command.key, disabled: null }))
  vi.stubGlobal("fetch", async (path: string, init: RequestInit) => {
    if (path.endsWith("/browser_errors")) return new Response(null, { status: 204 })
    if (path.endsWith("/discover")) return Response.json({ rows: keys, failed: false })
    if (path.endsWith("/lookup")) return Response.json({ rows: choices, failed: false })
    writes.push(init.method + " " + path)
    return Response.json({ message: "Saved" })
  })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  return { ...harness, writes }
}

it("covers the coworker inventory once and hands protected decisions to the owner", async () => {
  const { search, context } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory).sort((a, b) => a - b)).toEqual(Array.from({ length: 22 }, (_, i) => 367 + i))
  expect(rows.filter((row) => row.flow === "protected").flatMap((row) => row.inventory)).toEqual([371, 373, 379, 387, 388])
  expect(rows.find((row) => row.key === "remove_from_chat")?.flow).toBe("form-confirmation")
  context.update({ ...roster, route: "/jobs" })
  expect(await search()).toEqual([])
})

it("withdraws confirmations after a current identity change and plugin disablement", async () => {
  const { context, client, search, writes } = setup()
  context.update({ ...roster, route: "/coworkers/9" })
  context.publish({ current: target })
  const [row] = await search("archive coworker")
  const first = client.prepare(row)!
  await first.execute()
  context.publish({ current: { ...target, revision: "new" } })
  await first.execute(true)
  const second = client.prepare((await search("archive coworker"))[0])!
  context.update({ ...roster, plugins: [] })
  await second.execute(true)
  expect(await search()).toEqual([])
  expect(writes).toEqual([])
})

it("requires a returned choice and confirmation, then sends its exact revision once", async () => {
  const { client, search, writes, signal } = setup()
  const [row] = await search("restore")
  expect(client.prepare(row, undefined, target)).toBeUndefined()
  const [choice] = await client.lookup(row, "river", signal)
  const prepared = client.prepare(row, undefined, choice)!
  await prepared.execute()
  expect(writes).toEqual([])
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  await prepared.execute(true)
  expect(writes).toEqual([expect.stringMatching(/^POST \/api\/v1\/app\/coworkers\/9\/restore\?.*action_revision=older/)])
})

async function openPicker(profile = false) {
  const coworker = {
    id: 9,
    handle: "river",
    name: "River",
    action_revision: "older",
    path: "/coworkers/9",
    state: "active",
    role_summary: null,
    accent_hex: "",
    avatar_key: null,
    avatar_url: null
  }
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[profile ? coworker.path : "/coworkers"]}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: ["coworkers"] } }}>
          <CoworkerActions coworker={profile ? coworker : undefined} />
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(screen.getByRole("button", { name: "Actions" }))
  return within(await screen.findByRole("dialog"))
}

it("distinguishes immediate actions from handoffs and target selection before hover", async () => {
  setup()
  const modal = await openPicker(true)
  for (const name of [/Start chat/, /Test remote/]) {
    const action = await modal.findByRole("button", { name })
    expect(action).toHaveTextContent("@river")
    expect(action).toHaveTextContent("↵")
  }
  expect(modal.getByRole("button", { name: /Edit grant/ })).toHaveTextContent("›")
  expect(modal.getByRole("button", { name: /Edit schedule/ })).toHaveTextContent("Choose a target")
})

it("shows keyboard hints and lets Escape dismiss the picker without executing a command", async () => {
  const { writes } = setup()
  const modal = await openPicker()
  await modal.findByRole("button", { name: /Archive coworker/ })
  for (const hint of ["↑ ↓ Move", "↵ Select", "Esc Cancel"]) {
    expect(modal.getByText(hint)).toBeVisible()
  }
  fireEvent.keyDown(modal.getByRole("textbox"), { key: "Escape" })
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("shows why a roster target is busy and prevents keyboard confirmation", async () => {
  const { writes } = setup([{ ...target, type: "coworkers.busy", label: "@river · Work in progress" }])
  const modal = await openPicker()
  const chat = await modal.findByRole("button", { name: /Start chat/ })
  expect(chat).toHaveTextContent("›")
  fireEvent.click(modal.getByRole("button", { name: /Archive coworker/ }))
  expect(await modal.findByRole("button", { name: /Work in progress/ })).toBeDisabled()
  fireEvent.keyDown(modal.getByRole("textbox"), { key: "Enter" })
  expect(modal.queryByRole("heading")).toBeNull()
  expect(writes).toEqual([])
})

it("renders the registered plugin picker and cancels without archiving", async () => {
  const { writes } = setup()
  const modal = await openPicker()
  const search = modal.getByRole("textbox")
  fireEvent.change(search, { target: { value: "archive" } })
  await modal.findByRole("button", { name: /Archive coworker/ })
  fireEvent.keyDown(search, { key: "Enter" })
  await modal.findByRole("button", { name: /@river/ })
  fireEvent.click(modal.getByRole("button", { name: /← Archive coworker/ }))
  expect(search).toHaveValue("archive")
  fireEvent.click(await modal.findByRole("button", { name: /Archive coworker/ }))
  fireEvent.click(await modal.findByRole("button", { name: /@river/ }))
  expect(await modal.findByRole("heading", { name: /Archive coworker.*@river/ })).toBeVisible()
  fireEvent.click(modal.getByRole("button", { name: "Cancel" }))
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("keeps discovered commands searchable during a subsequent outage and distinguishes an unmatched query", async () => {
  setup()
  const modal = await openPicker(true)
  await modal.findByRole("button", { name: /Resume schedule/ })
  vi.stubGlobal("fetch", async () => Response.json({ failed: true, rows: [] }))
  const search = modal.getByRole("textbox")
  fireEvent.change(search, { target: { value: "unmatched" } })
  expect(await modal.findByText("No matching actions.")).toBeVisible()
  fireEvent.click(modal.getByRole("button", { name: "Show all actions" }))
  expect(search).toHaveValue("")
  expect(modal.getByRole("button", { name: /Pause schedule/ })).toBeVisible()
  fireEvent.change(search, { target: { value: "resume" } })
  expect(await modal.findByRole("button", { name: /Resume schedule/ })).toBeVisible()
  expect(modal.queryByRole("button", { name: /Pause schedule/ })).toBeNull()
})

it("retries timed-out discovery with the same search and never executes a command", async () => {
  const { writes } = setup()
  const available = globalThis.fetch
  vi.stubGlobal("fetch", async (path: string, init: RequestInit) => {
    if (path.endsWith("/discover")) throw new DOMException("Timed out", "TimeoutError")
    return available(path, init)
  })
  const modal = await openPicker(true)
  const search = modal.getByRole("textbox")
  fireEvent.change(search, { target: { value: "resume" } })
  const retry = await modal.findByRole("button", { name: "Retry" })
  expect(modal.queryByText(/No matching/)).toBeNull()
  vi.stubGlobal("fetch", available)
  fireEvent.click(retry)
  expect(await modal.findByRole("button", { name: /Resume schedule/ })).toBeVisible()
  expect(search).toHaveValue("resume")
  expect(search).toHaveFocus()
  expect(writes).toEqual([])
})

it("retries a failed target lookup without losing the selected command or target query", async () => {
  const { writes } = setup()
  const modal = await openPicker()
  fireEvent.click(await modal.findByRole("button", { name: /Archive coworker/ }))
  await modal.findByRole("button", { name: /@river/ })
  const available = globalThis.fetch
  vi.stubGlobal("fetch", async (path: string, init: RequestInit) => {
    if (path.endsWith("/lookup")) return Response.json({ failed: true, rows: [] })
    return available(path, init)
  })
  const search = modal.getByRole("textbox", { name: "Archive coworker" })
  fireEvent.change(search, { target: { value: "river" } })
  const retry = await modal.findByRole("button", { name: "Retry" })
  expect(modal.queryByRole("button", { name: /@river/ })).toBeNull()
  vi.stubGlobal("fetch", available)
  fireEvent.click(retry)
  expect(await modal.findByRole("button", { name: /@river/ })).toBeVisible()
  expect(search).toHaveValue("river")
  expect(writes).toEqual([])
})
