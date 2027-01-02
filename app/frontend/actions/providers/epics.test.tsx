import { act, fireEvent, screen } from "@testing-library/react"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { jsonResponse } from "../../testSupport"
import { actionHarness } from "../testing"
import epics from "./epics"

const target = { type: "epic", id: "77", revision: "v2" }
const preview = { slug: "EPIC-23", title: "Release", path: "/epics/77", repository_id: 3 }

afterEach(() => vi.unstubAllGlobals())

function setup(key: string, details = {}, current = true, status = 200) {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  if (current) harness.context.publish({ current: target })
  const writes: unknown[] = []
  vi.stubGlobal("fetch", async (input: string, init: RequestInit) => {
    const body = init.body ? JSON.parse(String(init.body)) : {}
    if (input.endsWith("/discover")) return jsonResponse({ rows: body.provider === "core.epics" ? [{ key }] : [] })
    if (input.endsWith("/lookup")) return jsonResponse({ rows: [{ ...target, label: preview.slug }] })
    if (input.endsWith("/preview")) return jsonResponse({ ...preview, ...details }, status)
    if (input.endsWith("/history")) return jsonResponse(details)
    if (input.endsWith("/execute")) {
      writes.push(body)
      return jsonResponse({ message: "Saved" })
    }
    throw Error(input)
  })
  return { ...harness, search: harness.searchAll, writes }
}

it("maps all twenty inventory IDs to their Epic commands and resolves current or explicit targets", () => {
  const { context } = setup("claim", {}, false)
  const labels = [
    "New epic",
    "Edit epic",
    "Archive epic",
    "Claim epic",
    "Release claim",
    "Reassign owner",
    "Start epic",
    "Change state",
    "Add job",
    "Add dependency",
    "Remove dependency",
    "Set auto-approval",
    "Plan reversal",
    "Unland epic",
    "Copy identifier",
    "Copy epic link",
    "Compare history",
    "Start selected epics",
    "Move to backlog",
    "Restack epic"
  ]
  for (const current of [false, true]) {
    if (current) context.publish({ current: target })
    const commands = epics.commands(context.snapshot())
    labels.forEach((label, i) => {
      const id = i < 18 ? 218 + i : 547 + i - 18
      expect(commands.find((command) => command.inventory.includes(id))).toMatchObject({
        label,
        target: id === 218 ? "global" : id === 235 ? "selection" : current ? "current" : "explicit"
      })
    })
  }
})

it.each([
  ["identifier", "EPIC-23"],
  ["link", new URL("/epics/77", window.location.origin).href]
])("copies the verified %s for an explicit Epic", async (key, expected) => {
  const { client, signal, search } = setup(key, {}, false)
  const writeText = vi.fn()
  vi.stubGlobal("navigator", { clipboard: { writeText } })
  const [row] = await search()
  const [choice] = await client.lookup(row, "23", signal)
  expect(client.prepare(row)).toBeUndefined()
  await client.prepare(row, null, choice)!.execute()
  expect(writeText).toHaveBeenCalledWith(expected)
})

it("compares the selected change and dismisses without a write", async () => {
  const versions = [1, 2].map((id) => ({
    id,
    actor: { email_address: "editor@example.org" },
    created_at: "2026-01-01",
    title_before: "Draft " + id,
    title_after: "Edited " + id
  }))
  const { search, client, writes } = setup("history", { versions })
  const pending = client.prepare((await search())[0])!.execute()
  fireEvent.change(await screen.findByRole("combobox"), { target: { value: "1" } })
  expect(screen.getByText("Draft 2")).toBeVisible()
  expect(screen.getByText("Edited 2")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(await pending).toMatchObject({ status: "completed" })
  expect(writes).toEqual([])
})

it("reviews approval on the dedicated screen, with cancellation and a scoped save", async () => {
  const { client, search, writes } = setup("approval", { modes: ["never", "if_graders_pass"], mode: "never" })
  for (const cancel of [true, false]) {
    const pending = client.prepare((await search())[0])!.execute()
    fireEvent.change(await screen.findByRole("combobox"), { target: { value: "if_graders_pass" } })
    fireEvent.click(screen.getByRole("button", { name: "Review" }))
    expect(screen.getByText("When graders pass")).toBeVisible()
    if (cancel) {
      fireEvent.keyDown(document, { key: "Escape" })
      expect(await pending).toMatchObject({ status: "cancelled" })
      expect(writes).toEqual([])
    } else {
      fireEvent.click(screen.getByRole("button", { name: "Set auto-approval" }))
      expect(await pending).toMatchObject({ status: "handoff" })
      expect(writes).toEqual([expect.objectContaining({ command: "approval", targets: [target], value: "if_graders_pass" })])
    }
  }
})

it.each([
  { key: "state", details: { states: ["archived", "ready"] }, value: "ready", label: "Ready", action: "Change state" },
  {
    key: "remove_dependency",
    details: {
      dependencies: [
        { id: 18, label: "First prerequisite" },
        { id: 42, label: "Other prerequisite" }
      ]
    },
    value: "42",
    label: "Other prerequisite",
    action: "Remove dependency"
  }
])("reviews the chosen $key only after input and writes only on confirmation", async ({ key, details, value, label, action }) => {
  const { client, search, writes } = setup(key, details)
  for (const cancel of [true, false]) {
    const prepared = client.prepare((await search())[0])!
    expect(prepared.confirmation).toBe(false)
    const pending = prepared.execute()
    fireEvent.change(await screen.findByRole("combobox"), { target: { value } })
    fireEvent.click(screen.getByRole("button", { name: "Review" }))
    expect(screen.queryByRole("combobox")).toBeNull()
    expect(screen.getByText(label)).toBeVisible()
    expect(writes).toEqual([])
    if (cancel) {
      fireEvent.keyDown(document, { key: "Escape" })
      expect(await pending).toMatchObject({ status: "cancelled" })
      expect(writes).toEqual([])
    } else {
      fireEvent.click(screen.getByRole("button", { name: action }))
      expect(await pending).toMatchObject({ status: "completed" })
      expect(writes).toEqual([expect.objectContaining({ command: key, targets: [target], value })])
    }
  }
})

it("retires open forms on a target change", async () => {
  const { client, search, context, writes } = setup("state", { states: ["ready"] })
  const pending = client.prepare((await search())[0])!.execute()
  await screen.findByRole("dialog")
  act(() => {
    context.publish({ current: { ...target, revision: "v3" } })
  })
  expect(await pending).toBeUndefined()
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("submits only a confirmed intact selection in order", async () => {
  const { client, search, context, writes } = setup("bulk_start")
  const selection = [target, { ...target, id: "55" }]
  context.publish({ selection })
  const stale = client.prepare((await search())[0])!
  context.publish({ selection: [target] })
  await stale.execute(true)
  context.publish({ selection })
  const fresh = client.prepare((await search())[0])!
  await fresh.execute()
  expect(writes).toEqual([])
  await fresh.execute(true)
  expect(writes).toEqual([expect.objectContaining({ command: "bulk_start", targets: selection })])
})

it.each([
  ["new", "/epics/new"],
  ["edit", "/epics/77/edit"],
  ["job", "/jobs/new?repository_id=3&epic_id=77"]
])("hands %s to the exact product form", async (key, path) => {
  const { search, client, writes } = setup(key)
  const assign = vi.fn()
  vi.stubGlobal(
    "window",
    new Proxy(window, {
      get: (original, prop) => (prop === "location" ? { assign } : Reflect.get(original, prop))
    })
  )
  expect(await client.prepare((await search())[0])!.execute()).toMatchObject({ status: "handoff" })
  expect(assign).toHaveBeenCalledWith(path)
  expect(writes).toEqual([])
})

it.each(["plan", "unland"])("reviews the reversal for %s and only submits an approved plan", async (key) => {
  const plan = {
    subject: preview.slug,
    affected: ["JOB-3"],
    commits: ["abcdef"],
    files: ["README.md"],
    dependents: [],
    deployment_stages: {},
    warnings: [],
    graders: ["docs"]
  }
  const { search, client, writes } = setup(key, { plan, review: "checked" })
  const pending = client.prepare((await search())[0])!.execute()
  expect(await screen.findByText(/README.md/)).toBeVisible()
  expect(writes).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: key === "plan" ? "Back" : "Unland epic" }))
  await pending
  expect(writes).toEqual(key === "plan" ? [] : [expect.objectContaining({ command: "unland", review: "checked", targets: [target] })])
})

it("closes an empty restack plan without dispatching repairs", async () => {
  const { search, client, writes } = setup("restack", { plan: { branch_order: [], actions: [], skipped_nodes: [] } })
  const pending = client.prepare((await search())[0])!.execute()
  fireEvent.click(await screen.findByRole("button", { name: "Back" }))
  expect(await pending).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
})

it("reports a stale picker choice without opening a form or trying another Epic", async () => {
  const { client, search, writes, signal } = setup("reassign", { error: { code: "stale_epic", message: "Review again" } }, false, 409)
  const [row] = await search()
  const [choice] = await client.lookup(row, "23", signal)
  expect(await client.prepare(row, null, choice)!.execute()).toMatchObject({ status: "cancelled", message: "Review again" })
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})
