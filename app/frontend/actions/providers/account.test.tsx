import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { jsonResponse } from "../../testSupport"
import { PreferenceActionForm } from "../../routes/accountActionForms"
import { actionHarness, scope } from "../testing"
import account from "./account"

afterEach(() => vi.restoreAllMocks())

function setup() {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  harness.context.update({ ...scope, route: "/credentials" })
  harness.context.publish({ focus: { type: "tour", id: "dashboard", revision: "1" } })
  const target = { type: "device", id: "12", revision: "old", label: "Phone" }
  const writes: string[] = []
  const commands = account.commands(harness.context.snapshot())
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url, options) => {
    if (String(url).endsWith("/discover")) {
      const { provider } = JSON.parse(String(options?.body))
      return jsonResponse({ rows: provider === "core.account" ? commands.map(({ key }) => ({ key })) : [] })
    }
    if (String(url).endsWith("/lookup")) return jsonResponse({ rows: [target] })
    writes.push(String(url))
    return jsonResponse({ credential_test: { ok: true, message: "private probe output" } })
  })
  return { ...harness, target, writes, fetch }
}

it("discovers each account and credentials inventory ID with its owner workflow", async () => {
  const { search } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual(Array.from({ length: 31 }, (_, i) => 473 + i))
  expect(rows.filter((row) => row.flow === "confirmation").flatMap((row) => row.inventory)).toEqual([479, 480, 483, 487])
  expect(rows.filter((row) => row.flow === "direct").flatMap((row) => row.inventory)).toEqual([484, 493])
  expect(rows.find((row) => row.label === "Rotate API token")).toMatchObject({ target: "explicit", flow: "protected" })
})

it("requires confirmation and rejects a device changed since selection", async () => {
  const { client, search, signal, target, writes } = setup()
  const [row] = await search("unregister device")
  const [device] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, null, device)!
  expect(await prepared.execute()).toBeUndefined()
  target.revision = "changed"
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
  const [fresh] = await search("unregister device")
  const [choice] = await client.lookup(fresh, "", signal)
  expect(await client.prepare(fresh, null, choice)!.execute(true)).toMatchObject({ status: "completed" })
  expect(writes).toEqual([expect.stringContaining("mobile_devices/unregister?action_account=1&action_revision=changed&id=12")])
})

it("reports only the outcome of a Claude CLI probe and discards arbitrary input", async () => {
  const { client, search, writes, fetch } = setup()
  const [row] = await search("test Claude CLI")
  const result = await client.prepare(row, { token: "unrequested" })!.execute()
  expect(result).toEqual({ status: "completed", message: "Test passed." })
  expect(writes).toEqual(["/api/v1/app/credentials/test_claude_cli"])
  expect(JSON.stringify(fetch.mock.calls)).not.toContain("unrequested")
})

it("saves a manually chosen time zone through the account form", async () => {
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url) =>
      String(url).endsWith("/bootstrap")
        ? jsonResponse({ time_zones: { user: { mode: "manual", name: "Pacific/Auckland" } } })
        : jsonResponse({ mode: "manual", time_zone: "Europe/Berlin" })
    )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/settings/preferences?action=timeZone"]}>
        <PreferenceActionForm />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByLabelText("Set time zone")).toHaveValue("Pacific/Auckland")
  fireEvent.change(screen.getByLabelText("Set time zone"), { target: { value: "Europe/Berlin" } })
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByRole("status")).toHaveTextContent("Saved.")
  expect(fetch).toHaveBeenCalledWith(
    "/api/v1/app/user_time_zone",
    expect.objectContaining({ method: "PATCH", body: JSON.stringify({ time_zone: "Europe/Berlin", mode: "manual" }) })
  )
})

it("saves the visible reordered sidebar through the owner endpoint", async () => {
  let order: string[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (String(url).endsWith("/sidebar_pages")) return jsonResponse({ pages: [] })
    if (String(url).endsWith("/sidebar_nav_order")) order = JSON.parse(String(init?.body)).order
    return jsonResponse({ current_user: { sidebar_nav_order: order }, team_user_count: 1 })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/settings/preferences?action=reorderSidebar"]}>
        <PreferenceActionForm />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: "Move Dashboard down" }))
  expect(screen.getByRole("button", { name: "Move Repositories up" })).toBeDisabled()
  fireEvent.click(screen.getByRole("button", { name: "Save" }))
  expect(await screen.findByRole("status")).toHaveTextContent("Saved.")
  expect(order.slice(0, 2)).toEqual(["repositories", "dashboard"])
})

it("rechecks the selected provider through its availability workflow", async () => {
  const { client, search, signal, target, fetch } = setup()
  Object.assign(target, { type: "recheck", id: "codex", label: "Codex" })
  const [row] = await search("Recheck provider")
  const [choice] = await client.lookup(row, "", signal)
  expect(await client.prepare(row, null, choice)!.execute()).toMatchObject({ status: "completed" })
  expect(fetch).toHaveBeenCalledWith(
    "/api/v1/app/credentials/recheck_provider_availability",
    expect.objectContaining({ method: "POST", body: JSON.stringify({ provider: "codex" }) })
  )
})

it.each([
  ["Clear credential", "clearCredential", "github_token", "/credentials"],
  ["Link platform", "linkPlatform", "slack", "/settings/connected_platforms"],
  ["Override availability", "override", "codex", "/settings/agent"],
  ["Revoke MCP bridge token", "bridge", "12", "/credentials"]
])("opens %s with the selected target", async (label, type, id, path) => {
  const { client, search, signal, target } = setup()
  Object.assign(target, { type, id })
  const [row] = await search(label)
  const [choice] = await client.lookup(row, "", signal)
  const assign = vi.fn()
  vi.stubGlobal("window", Object.create(window, { location: { value: { assign } } }))
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  expect(await client.prepare(row, null, choice)!.execute()).toMatchObject({ status: "handoff" })
  const url = new URL(assign.mock.calls[0][0], "https://example.org")
  expect(url.pathname).toBe(path)
  expect(url.searchParams.get("target")).toBe(id)
  if (type === "clearCredential") expect(Object.fromEntries(url.searchParams)).toMatchObject({ action_account: "1", action_revision: "old" })
})
