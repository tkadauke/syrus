import { fireEvent, screen } from "@testing-library/react"
import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "../testing"
import { jsonResponse } from "../../testSupport"
import administration from "./administration"
import { i18nReady } from "../../i18n"

const context = { ...scope, selection: [] }
const target = { type: "maintenance_task", id: "42", revision: "1", label: "Backfill agents" }

function setup(key: string, choice = target) {
  const writes: unknown[] = []
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    if (url.endsWith("/discover")) return jsonResponse({ rows: [{ key }] })
    if (url.endsWith("/admin/settings")) return jsonResponse({ settings: { report_issue_repo_slug: "example/project" } })
    if (url.endsWith("/lookup")) return jsonResponse({ rows: [choice] })
    if (url.endsWith("/maintenance_tasks/42")) return jsonResponse({ id: 42, action_revision: "1", title: "Backfill agents", summary: "Update agent records" })
    writes.push([url, init?.body ? JSON.parse(String(init.body)) : undefined])
    return jsonResponse({ ok: true, message: "Sent" })
  })
  const harness = actionHarness(administration)
  onTestFinished(() => {
    harness.dispose()
    fetch.mockRestore()
  })
  return { ...harness, writes }
}

it("covers the core administration inventory and keeps destructive decisions on dedicated screens", async () => {
  await i18nReady
  const commands = administration.commands(context)
  const ids = commands.flatMap((c) => c.inventory)
  expect(ids).toEqual([...Array.from({ length: 29 }, (_, i) => 614 + i), ...Array.from({ length: 11 }, (_, i) => 646 + i)])
  for (const command of commands) {
    expect(command.label).not.toMatch(/^operations\./)
    if ([618, 619, 621, 622, 623, 624, 625, 627, 628, 633, 634, 635, 636, 637, 638, 639, 648].includes(command.inventory[0]))
      expect(command.flow).toBe("protected")
  }
})

it("uses the exact choice only after approval and retires the review on route change", async () => {
  const { client, context, search, signal, writes } = setup("pause_task")
  const [row] = await search("Pause task")
  const [choice] = await client.lookup(row, "backfill", signal)
  const review = client.prepare(row, null, choice)!
  await review.execute()
  expect(writes).toEqual([])
  context.update({ ...scope, route: "/admin/maintenance_tasks/42" })
  await review.execute(true)
  expect(writes).toEqual([])
  context.publish({ current: target })
  const [current] = await search("Pause task")
  expect(current.target).toBe("current")
  await client.prepare(current)!.execute(true)
  expect(writes).toEqual([["/api/v1/app/admin/operations/pause_task", { account: 1, target }]])
})

it("lets the operator cancel or submit an invitation from the owner form", async () => {
  const { client, search, writes } = setup("invite_user")
  const open = async () => {
    const [row] = await search("Invite user")
    const result = client.prepare(row)!.execute()
    return { result, field: await screen.findByLabelText("Email address") }
  }
  const first = await open()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(await first.result).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
  const second = await open()
  fireEvent.change(second.field, { target: { value: "new@example.org" } })
  fireEvent.click(screen.getByRole("button", { name: "Invite user" }))
  expect(await second.result).toMatchObject({ status: "completed" })
  expect(writes).toEqual([["/api/v1/app/admin/invitations", { invitation: { email_address: "new@example.org" } }]])
})

it("shows the reviewed workspace and never deletes it on dismissal", async () => {
  const { client, search, signal, writes } = setup("cleanup_workspace", { ...target, type: "workflow", label: "Failed workflow" })
  const [row] = await search("Clean workspace")
  const [choice] = await client.lookup(row, "42", signal)
  const pending = client.prepare(row, null, choice)!.execute()
  expect((await screen.findByText(/Failed workflow/)).textContent).toMatch(/lose the ability to retry/)
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(await pending).toMatchObject({ status: "cancelled" })
  expect(writes).toEqual([])
})

it.each([
  ["pause_polling", "console/pause_polling"],
  ["resume_polling", "console/unpause_polling"],
  ["pause_runs", "console/pause_runs"],
  ["resume_runs", "console/unpause_runs"],
  ["clear_github_cache", "console/clear_github_cache"],
  ["sync_installations", "github_app/sync_installations"],
  ["refresh_installation", "installations/refresh"]
])("requires confirmation before submitting %s to its owner", async (key, path) => {
  const { search, client, writes } = setup(key)
  const row = (await search()).find((item) => item.key === key)!
  const prepared = client.prepare(row)!
  await prepared.execute()
  expect(writes).toEqual([])
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  expect(writes).toEqual([["/api/v1/app/admin/" + path, undefined]])
})

it("closes a pending report when access changes without filing an issue", async () => {
  const { search, client, writes, context } = setup("report_issue")
  const [row] = await search("Report issue")
  const result = client.prepare(row)!.execute()
  await screen.findByRole("dialog", { name: "Report issue" })
  context.update({ ...scope, account: 2 })
  expect(await result).toBeUndefined()
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it.each([true, false])("reviews the selected maintenance task before starting it (cancel = %s)", async (cancel) => {
  const { client, search, signal, writes } = setup("start_task")
  const [row] = await search("Start task")
  const [choice] = await client.lookup(row, "backfill", signal)
  const prepared = client.prepare(row, null, choice)!
  await prepared.execute()
  expect(writes).toEqual([])
  const pending = prepared.execute(true)
  await screen.findByText(/Update agent records/)
  expect(writes).toEqual([])
  const submit = screen.getByRole("button", { name: "Start task" })
  fireEvent.click(submit)
  expect(writes).toEqual([])
  if (cancel) fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  else {
    fireEvent.click(screen.getByRole("checkbox", { name: /reviewed/ }))
    fireEvent.click(submit)
  }
  expect(await pending).toMatchObject({ status: cancel ? "cancelled" : "completed" })
  expect(writes).toEqual(cancel ? [] : [["/api/v1/app/admin/operations/start_task", { account: 1, target }]])
})

it("refuses to review a maintenance task that changed after selection", async () => {
  const { client, search, signal, writes } = setup("start_task", { ...target, revision: "old" })
  const [row] = await search("Start task")
  const [choice] = await client.lookup(row, "backfill", signal)
  await expect(client.prepare(row, null, choice)!.execute(true)).rejects.toThrow()
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})
