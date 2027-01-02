import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { ReleaseOperation } from "../../routes/ReleaseOperation"
import { jsonResponse } from "../../testSupport"
import { actionHarness, book, scope } from "../testing"
import provider from "./releases"

afterEach(() => vi.restoreAllMocks())

const choice = { type: "build", id: "27", revision: "v2", label: "27 linux" }
function harness(keys: string[], disabled: string | null = null) {
  const actions = actionHarness("core.releases")
  onTestFinished(actions.dispose)
  const writes: { path: string; body: unknown }[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = String(input)
    const body = JSON.parse(String(init?.body))
    if (path.endsWith("/discover")) return jsonResponse({ rows: body.provider === "core.releases" ? keys.map((key) => ({ key, disabled })) : [] })
    if (path.endsWith("/lookup")) return jsonResponse({ rows: [choice] })
    writes.push({ path, body })
    return jsonResponse({ ok: true })
  })
  return { ...actions, writes }
}

it("discovers the complete release inventory with the review flows assigned by the owner", async () => {
  const commands = provider.commands({ ...scope, selection: [] })
  const { search } = harness(commands.map(({ key }) => key))
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory).sort((a, b) => a - b)).toEqual(Array.from({ length: 29 }, (_, i) => 657 + i))
  const flows = new Map(rows.map((row) => [row.inventory[0], row.flow]))
  for (const [id, flow] of flows) {
    const special: Record<number, string> = {
      663: "form",
      664: "picker",
      665: "picker",
      667: "confirmation",
      671: "direct",
      673: "confirmation",
      674: "direct",
      675: "confirmation"
    }
    expect(flow, String(id)).toBe(special[id] ?? "protected")
  }
  expect((await search("Plugin Configure plugin"))[0].id).toBe("core.releases.configure")
  expect((await search("Infrastructure Force terminate worker"))[0].inventory).toEqual([681])
})

it("retains the exact current plugin and drops a preparation on context change", async () => {
  const { client, search, context, writes } = harness(["configure"])
  const plugin = { ...book, type: "plugin" }
  const remove = context.publish({ current: plugin })
  const review = client.prepare((await search())[0])!
  expect(review.targets).toEqual([plugin])
  remove()
  await review.execute()
  expect(writes).toEqual([])
  expect((await search())[0].target).toBe("explicit")
})

it("withholds denied rows and blocks preparation when the owner reports a temporary reason", async () => {
  const { client, search } = harness(["advance"], "No active version")
  expect(await search("activate release")).toEqual([])
  const [row] = await search("advance")
  expect(row.disabled).toBe("No active version")
  expect(client.prepare(row)).toBeUndefined()
})

it.each([
  ["cancelBuild", "cancel_build"],
  ["discardChanges", "discard_changes"]
])("requires approval for %s and submits only the picked revision", async (key, endpoint) => {
  const { client, signal, search, writes } = harness([key])
  const [row] = await search()
  const [selected] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, selected)!
  await prepared.execute()
  expect(writes).toEqual([])
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  expect(writes).toEqual([{ path: "/api/v1/app/admin/release_operations/" + endpoint, body: { account: 1, target: choice } }])
})

function renderOperation() {
  const writes: unknown[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (String(input).endsWith("/review")) return jsonResponse({ label: "mac-a · v1" })
    writes.push({ path: String(input), body: JSON.parse(String(init?.body)) })
    return jsonResponse({ state: "force_terminate_requested", message: "Restart requested" })
  })
  render(
    <MemoryRouter initialEntries={["/admin/runtime_images?releaseAction=forceTerminate&account=1&type=drain&id=5&revision=abc"]}>
      <QueryClientProvider client={new QueryClient()}>
        <ReleaseOperation />
      </QueryClientProvider>
    </MemoryRouter>
  )
  return writes
}

it("keeps force termination on the review screen and cancels without writing", async () => {
  const writes = renderOperation()
  expect(await screen.findByText("mac-a · v1")).toBeVisible()
  expect(screen.getByRole("button", { name: "Force terminate worker" })).toBeDisabled()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(screen.queryByRole("checkbox")).toBeNull()
  expect(writes).toEqual([])
})

it("requests termination of the reviewed drain only after acknowledging the risk", async () => {
  const writes = renderOperation()
  fireEvent.click(await screen.findByRole("checkbox"))
  fireEvent.click(screen.getByRole("button", { name: "Force terminate worker" }))
  expect(await screen.findByRole("status")).toHaveTextContent("Restart requested")
  expect(writes).toEqual([
    {
      path: "/api/v1/app/admin/release_operations/force_terminate",
      body: expect.objectContaining({ account: 1, target: { type: "drain", id: "5", revision: "abc" } })
    }
  ])
})

it.each([
  ["exportLockfile", "/api/v1/app/admin/plugin_installer/lockfile", "syrus-plugins.lock.yml"],
  ["auditImages", "/api/v1/app/admin/runtime_images/audit.csv", "audit.csv"]
])("downloads the authorized %s attachment", async (key, endpoint, filename) => {
  const { client, search } = harness([key])
  const [row] = await search()
  const filenames: string[] = []
  vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (this: HTMLAnchorElement) {
    filenames.push(this.download)
  })
  vi.mocked(window.fetch).mockImplementationOnce(async (path) => {
    expect(path).toBe(endpoint)
    return new Response("contents", { headers: { "content-disposition": `attachment; filename="${filename}"` } })
  })
  vi.stubGlobal(
    "URL",
    class extends URL {
      static createObjectURL() {
        return "blob:download"
      }
      static revokeObjectURL() {}
    }
  )
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  await client.prepare(row)!.execute()
  expect(filenames).toEqual([filename])
})

it("queues reconciliation only after confirmation", async () => {
  const { client, search } = harness(["reconcileImages"])
  const prepared = client.prepare((await search())[0])!
  const request = vi.mocked(window.fetch).mockResolvedValueOnce(jsonResponse({ queued: true }))
  await prepared.execute()
  expect(request).not.toHaveBeenCalledWith("/api/v1/app/admin/runtime_images/reconcile", expect.anything())
  await prepared.execute(true)
  expect(request).toHaveBeenCalledWith("/api/v1/app/admin/runtime_images/reconcile", expect.objectContaining({ method: "POST" }))
})

it("cancels archive selection without creating a staged change", async () => {
  const { client, search, writes } = harness(["stageInstallation"])
  vi.spyOn(HTMLInputElement.prototype, "click").mockImplementation(function (this: HTMLInputElement) {
    this.dispatchEvent(new Event("cancel"))
  })
  expect(await client.prepare((await search())[0])!.execute()).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
})
