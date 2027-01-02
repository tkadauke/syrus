import { fireEvent, screen, waitFor, within } from "@testing-library/react"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import provider from "./invariants"

afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

const rule = { type: "invariant_rule", id: "8", revision: "original" }
const keys = [
  "create_target",
  "update_target",
  "create_rule",
  "preview",
  "test",
  "publish",
  "activate",
  "disable",
  "run",
  "cancel_check",
  "recheck",
  "disposition",
  "file_job",
  "job_policy",
  "schedule"
]

function setup(type = "invariant_rule", state = "queued") {
  const reads: string[] = []
  const writes: string[] = []
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (String(url).endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key })), failed: false })
    if (String(url).endsWith("/lookup")) return jsonResponse({ rows: [{ ...rule, type, label: "Selected" }], failed: false })
    if (init?.method !== "POST") {
      reads.push(String(url))
      const target = { id: 8, name: "Reporting", actions: ["connections", "edit", "test"], adapter: "postgresql" }
      const version = { id: 4, number: 1, editable: true, draft: { sql: "SELECT id FROM owners", identity_columns: ["id"] } }
      const rule = {
        id: 8,
        name: "Owners",
        actions: ["edit", "activate", "test", "cursor"],
        state: "draft",
        target_id: 7,
        interval_seconds: 60,
        versions: [version]
      }
      const violation = { id: 8, decide: true }
      const filing = {
        rule_id: 3,
        violation_id: 8,
        requested_outcome: "investigate",
        repository: "org/example",
        rendered_prompt: "Review",
        confirmation: "token"
      }
      if (String(url).endsWith("invariants")) return jsonResponse({ rules: true, create_target: true })
      if (String(url).includes("/targets?")) return jsonResponse({ targets: [] })
      if (String(url).includes("/targets/")) return jsonResponse({ target })
      if (String(url).includes("/violations/")) return jsonResponse({ violation, filing })
      return jsonResponse({ rule, version })
    }
    writes.push(String(url))
    if (String(url).includes("/test?")) return jsonResponse({ status: "ok" })
    return jsonResponse({ state })
  })
  return { ...harness, writes, reads }
}

it("maps each inventory row to its localized workflow and keeps pack context separate", async () => {
  const { search, context } = setup()
  context.publish({ current: { ...rule, type: "invariant_pack" } })
  const rows = await search("Invariant")
  for (const [offset, key] of keys.entries()) {
    const id = 415 + offset
    expect(rows.find((row) => row.key === key)).toMatchObject({
      group: "Invariant",
      inventory: [id],
      target: id === 415 ? "global" : "explicit",
      flow: id === 428 ? "protected" : id >= 420 && id <= 425 ? "confirmation" : "form"
    })
  }
})

it.each([
  ["disable", "rule", "rules/8/disable", "disabled"],
  ["run", "rule", "rules/8/checks", "queued"],
  ["cancel_check", "check", "checks/8/cancel", "cancelling"],
  ["recheck", "violation", "violations/8/recheck", "queued"]
])("confirms %s against the picked identity exactly once", async (key, kind, path, state) => {
  const { client, signal, search, writes } = setup("invariant_" + kind, state)
  const row = (await search()).find((item) => item.key === key)!
  const [choice] = await client.lookup(row, "", signal)
  const pending = client.prepare(row, undefined, choice)!
  await pending.execute()
  expect(writes).toEqual([])
  expect(await pending.execute(true)).toMatchObject({ status: "completed", invalidate: ["/data_invariants"] })
  await pending.execute(true)
  expect(writes).toEqual(["/api/v1/app/data_invariants/" + path + "?intent=" + key + "&actor=1&revision=original"])
})

it("retires a current confirmation on a revision change or plugin removal", async () => {
  const { client, context, search, writes } = setup()
  context.publish({ current: rule })
  const [row] = await search("Disable rule")
  expect(row.target).toBe("current")
  const pending = client.prepare(row)!
  context.publish({ current: { ...rule, revision: "changed" } })
  await pending.execute(true)
  const prepared = client.prepare((await search("Disable rule"))[0])!
  context.update({ ...scope, plugins: [] })
  await prepared.execute(true)
  expect(await search()).toEqual([])
  expect(writes).toEqual([])
})

it.each([
  ["create_target", "global", "targets", "Save target"],
  ["update_target", "target", "targets/8", "Save target"],
  ["create_rule", "target", "targets/8", "Test and save version"],
  ["preview", "target", "targets/8", "Test query"],
  ["test", "rule", "rules/8", "Test query"],
  ["publish", "rule", "rules/8", "Test and save version"],
  ["activate", "rule", "rules/8", "Test and activate"],
  ["disposition", "violation", "violations/8", "Record decision"],
  ["file_job", "violation", "violations/8", "Confirm filing"],
  ["job_policy", "rule", "rules/8", "Save policy"],
  ["schedule", "rule", "rules/8", "Save schedule"]
])("opens only the scoped %s form without writing", async (key, kind, path, button) => {
  const { client, context, search, writes, reads } = setup()
  context.publish({ current: { ...rule, type: "invariant_" + kind } })
  const row = (await search()).find((item) => item.key === key)!
  const prepared = client.prepare(row)!
  const destination = "/data_invariants/" + path + "?intent=" + key + "&actor=1" + (kind === "global" ? "" : "&revision=original")
  if (key === "job_policy") {
    const assign = vi.fn()
    vi.stubGlobal("window", { location: { assign } })
    expect(await prepared.execute()).toEqual({ status: "handoff" })
    expect(assign).toHaveBeenCalledWith(destination)
    return
  }
  if (prepared.confirmation) {
    await prepared.execute()
    expect(screen.queryByRole("dialog")).toBeNull()
  }
  const result = prepared.execute(true)
  await waitFor(() => expect(reads).toContain("/api/v1/app" + destination))
  expect(await screen.findByRole("button", { name: button })).toBeVisible()
  fireEvent.click(await screen.findByRole("button", { name: "Back" }))
  expect(await result).toEqual({ status: "cancelled" })
  expect(writes).toEqual([])
})

it("submits a selected schedule and refreshes the plugin only after saving", async () => {
  const { client, context, search, writes } = setup()
  context.publish({ current: rule })
  const [row] = await search("Change schedule")
  const result = client.prepare(row)!.execute()
  fireEvent.change(await screen.findByRole("spinbutton"), { target: { value: "75" } })
  fireEvent.click(screen.getByRole("button", { name: "Save schedule" }))
  expect(await result).toEqual({ status: "completed", invalidate: ["/data_invariants"] })
  expect(writes).toEqual(["/api/v1/app/data_invariants/rules/8/schedule?intent=schedule&actor=1&revision=original"])
})

it("removes a draft when plugin access disappears while the form is open", async () => {
  const { client, context, search, writes } = setup()
  context.publish({ current: rule })
  const [row] = await search("Change schedule")
  const result = client.prepare(row)!.execute()
  await screen.findByRole("spinbutton")
  context.update({ ...scope, plugins: [] })
  expect(await result).toBeUndefined()
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("returns from publish confirmation to the edited SQL on a single Escape", async () => {
  const { client, context, search, writes } = setup()
  context.publish({ current: rule })
  const [row] = await search("Publish rule")
  const result = client.prepare(row)!.execute(true)
  const sql = "SELECT id FROM owners WHERE active"
  fireEvent.change(await screen.findByRole("textbox", { name: "Read-only SQL query" }), { target: { value: sql } })
  const save = screen.getByRole("button", { name: "Test and save version" })
  save.focus()
  fireEvent.click(save)
  await screen.findByRole("dialog", { name: "Confirm Publish rule" })
  fireEvent.keyDown(document.activeElement!, { key: "Escape" })
  await waitFor(() => expect(screen.queryByRole("dialog", { name: "Confirm Publish rule" })).toBeNull())
  expect(screen.getByRole("textbox", { name: "Read-only SQL query" })).toHaveValue(sql)
  expect(save).toHaveFocus()
  expect(within(screen.getByRole("dialog", { name: "Publish rule" })).getByText("Esc")).toBeVisible()
  fireEvent.keyDown(save, { key: "Escape" })
  expect(await result).toEqual({ status: "cancelled" })
  expect(writes).toEqual([])
})

it("tests the selected version from activation without activating it", async () => {
  const { client, context, search, writes } = setup()
  context.publish({ current: rule })
  const [row] = await search("Activate rule")
  const result = client.prepare(row)!.execute(true)
  fireEvent.click(await screen.findByRole("button", { name: "Test query" }))
  expect(await screen.findByRole("status")).toHaveTextContent("ok")
  expect(writes).toEqual(["/api/v1/app/data_invariants/rules/8/test?intent=activate&actor=1&revision=original"])
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(await result).toEqual({ status: "cancelled" })
})
