import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { ActionScope, useActionContext } from "../ActionScope"
import { actionHarness } from "../testing"
import type { JobDetailPayload } from "../../api/jobs"
import { jsonResponse } from "../../testSupport"
import { jobDetailPayload } from "../../test/app/jobPayloads"
import { JobLifecycleReview } from "../../routes/jobDetail/JobLifecycleReview"
import { useJobCommand } from "../../routes/jobDetail/command"
import provider from "./job_lifecycle"

afterEach(() => vi.unstubAllGlobals())

const target = { type: "job", id: "42", revision: "7" }

function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const commands = provider.commands(harness.context.snapshot())
  vi.stubGlobal("fetch", async (path: string, init: RequestInit) => {
    const request = JSON.parse(String(init.body))
    if (request.provider !== "core.job_lifecycle") return jsonResponse({ rows: [] })
    return jsonResponse({ rows: path.endsWith("lookup") ? [{ ...target, label: "Repair aqueduct" }] : commands.map(({ key }) => ({ key })) })
  })
  return harness
}

it("discovers every lifecycle inventory row with a distinct ID and binds current choices to their revision", async () => {
  const { context, search, client } = setup()
  context.publish({ current: target })
  const rows = await search("Job")
  expect(rows.flatMap((row) => row.inventory).sort((a, b) => a - b)).toEqual([...Array.from({ length: 26 }, (_, index) => index + 95), 540])
  for (const row of rows) {
    expect(row.label).not.toMatch(/lifecycle\./)
    expect(row.target).toBe(row.inventory[0] <= 96 ? "global" : "current")
  }
  const prepared = client.prepare(rows.find((row) => row.label === "Restart")!)!
  expect(prepared.targets).toEqual([target])
  context.publish({ current: { ...target, revision: "8" } })
  expect(await prepared.execute()).toBeUndefined()
})

it("requires an actual explicit choice and retires it on a new lookup", async () => {
  const { search, client, signal } = setup()
  const [row] = await search("Move to backlog")
  expect(row.target).toBe("explicit")
  expect(client.prepare(row)).toBeUndefined()
  const [choice] = await client.lookup(row, "42", signal)
  const review = client.prepare(row, null, choice)!
  expect(review.targets).toEqual([choice])
  await client.lookup(row, "43", signal)
  expect(await review.execute()).toBeUndefined()
})

function show(action: string, revision = "7", options: unknown[] = [], configure?: (payload: JobDetailPayload) => void) {
  const posts: { path: string; body: unknown }[] = []
  vi.stubGlobal("fetch", async (path: string, init: RequestInit) => {
    if (init.method === "POST") {
      posts.push({ path, body: JSON.parse(String(init.body)) })
      return jsonResponse({ message: "Done" })
    }
    return jsonResponse({ options })
  })
  const payload = jobDetailPayload() as unknown as JobDetailPayload
  payload.job.entity_revision = 7
  configure?.(payload)
  const client = new QueryClient()
  const stores = new Set<NonNullable<ReturnType<typeof useActionContext>>>()
  function Page() {
    stores.add(useActionContext()!)
    const command = useJobCommand(42, ["jobs", "42", "detail", ""], undefined, () => {})
    return <JobLifecycleReview command={command} payload={payload} withPreviewStop={(proceed) => proceed()} />
  }
  const view = render(
    <MemoryRouter initialEntries={[`/jobs/42?job_action=${action}&expected_revision=${revision}&action_account=1`]}>
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: {} }}>
        <QueryClientProvider client={client}>
          <Page />
        </QueryClientProvider>
      </ActionScope>
    </MemoryRouter>
  )
  return { posts, view, store: [...stores][0] }
}

it("names the Job, explains restart and returns without mutating on Back", async () => {
  const { posts, store, view } = show("restart")
  expect(store.snapshot().current).toEqual(target)
  expect(await screen.findByText(/redirect dependent Jobs/)).toBeInTheDocument()
  expect(screen.getByText(/JOB-42 · Repair aqueduct/)).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(posts).toEqual([])
  view.unmount()
  expect(store.snapshot().current).toBeUndefined()
})

it("blocks a stale review even if the server read resolves", async () => {
  const { posts } = show("cancel", "6")
  expect(await screen.findByRole("alert")).toBeVisible()
  expect(screen.queryByRole("button", { name: "Cancel job" })).toBeNull()
  expect(posts).toEqual([])
})

it("explains backlog consequences and submits only after confirmation", async () => {
  const { posts } = show("release_from_backlog")
  expect(await screen.findByText(/may start immediately/)).toBeVisible()
  expect(posts).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Release from backlog" }))
  await waitFor(() => expect(posts).toEqual([{ path: "/api/v1/app/jobs/42/release_from_backlog", body: { action_account: "1", expected_revision: "7" } }]))
})

it.each([
  ["file_question_fix", "File question fix", "file_question_fix", { question_ids: "91", workflow_id: 12 }],
  ["open_in_local_mode", "Open in local mode", "open_in_local_mode", { chat_id: "91" }],
  ["dismiss_workflow", "Dismiss workflow", "workflows/91/dismiss", {}],
  ["repair", "Repair", "repair", { operation: "hold" }]
])("requires an explicit option for %s", async (key, label, suffix, body) => {
  const value = key === "repair" ? "hold" : "91"
  const { posts } = show(key, "7", [{ value, label: "Selected", workflow_id: 12 }])
  const submit = await screen.findByRole("button", { name: label })
  expect(submit).toBeDisabled()
  fireEvent.change(screen.getByRole("combobox"), { target: { value } })
  fireEvent.click(submit)
  await waitFor(() => expect(posts).toContainEqual({ path: `/api/v1/app/jobs/42/${suffix}`, body: expect.objectContaining(body) }))
})

it.each([
  ["New job", "/jobs/new"],
  ["Use prompt template", "/jobs/new#templates"],
  ["Restart", "/jobs/42?job_action=restart&action_account=1&expected_revision=7"],
  ["Close job", "/jobs/42?job_action=close&action_account=1&expected_revision=7"]
])("hands %s to its dedicated owner without submitting", async (label, destination) => {
  const { context, search, client } = setup()
  context.publish({ current: target })
  const row = (await search(label)).find((entry) => entry.label === label)!
  const assign = vi.fn()
  vi.stubGlobal("window", { location: { assign } })
  expect(await client.prepare(row)!.execute()).toEqual({ status: "handoff" })
  expect(assign).toHaveBeenCalledWith(destination)
})

it.each([
  ["start", "Start", "start"],
  ["move_to_backlog", "Move to backlog", "move_to_backlog"],
  ["accept_triage", "Accept triage", "accept_triage"],
  ["reject_triage", "Reject triage", "reject_triage"],
  ["cancel", "Cancel job", "cancel"],
  ["stop_landing", "Stop landing", "stop_landing"],
  ["approve", "Approve job", "approve"],
  ["unapprove", "Withdraw approval", "unapprove"],
  ["close_investigation", "Close investigation", "close_investigation"],
  ["reopen", "Reopen", "reopen"],
  ["pause", "Pause", "pause"],
  ["unpause", "Resume", "unpause"],
  ["cancel_local_mode", "Exit local mode", "cancel_local_mode"],
  ["open_in_coding_mode", "Open in coding mode", "open_in_coding_mode"]
])("confirms %s against the reviewed Job revision", async (key, label, suffix) => {
  const { posts } = show(key)
  const submit = await screen.findByRole("button", { name: label })
  expect(posts).toEqual([])
  expect(screen.queryByText(/lifecycle\.effects/)).toBeNull()
  fireEvent.click(submit)
  await waitFor(() =>
    expect(posts).toContainEqual({ path: `/api/v1/app/jobs/42/${suffix}`, body: expect.objectContaining({ expected_revision: "7", action_account: "1" }) })
  )
})

it("requires the selected closure reason and its evidence before confirming", async () => {
  const { posts } = show("close", "7", [{ value: "infeasible", requires_note: true }])
  const submit = await screen.findByRole("button", { name: "Close job" })
  expect(submit).toBeDisabled()
  fireEvent.change(screen.getByRole("combobox"), { target: { value: "infeasible" } })
  expect(submit).toBeDisabled()
  fireEvent.change(screen.getByRole("textbox", { name: "Explanation (required)" }), { target: { value: "No supported runtime" } })
  expect(posts).toEqual([])
  fireEvent.click(submit)
  await waitFor(() =>
    expect(posts).toContainEqual({
      path: "/api/v1/app/jobs/42/close",
      body: expect.objectContaining({ closure_reason: "infeasible", note: "No supported runtime" })
    })
  )
})

it("reviews the actual reset impact before discarding work", async () => {
  const { posts } = show("reset", "7", [], (payload) => {
    payload.actions.reset_job_action = { path: "/api/v1/app/jobs/42/reset", destroys: { branch: "work/repair", open_pr_number: 77, checkpoints: 2 } }
  })
  expect(await screen.findByText(/Delete branch work\/repair/)).toHaveTextContent(/77/)
  expect(posts).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Reset job" }))
  await waitFor(() => expect(posts).toContainEqual(expect.objectContaining({ path: "/api/v1/app/jobs/42/reset" })))
})

it("requires the dedicated placement audit reason", async () => {
  const { posts } = show("override_planned_execution", "7", [], (payload) => {
    payload.job.planned_execution_override = {
      eligible: true,
      profiles: [{ name: "linux", label: "Linux", capabilities: { os: ["linux"] } }],
      worker_availability: { linux: true }
    }
  })
  const submit = await screen.findByRole("button", { name: "Confirm placement change" })
  expect(submit).toBeDisabled()
  fireEvent.change(screen.getByRole("textbox", { name: "Audit reason" }), { target: { value: "Linux required" } })
  fireEvent.click(submit)
  await waitFor(() =>
    expect(posts).toContainEqual({
      path: expect.stringContaining("/override_planned_execution?"),
      body: { profile: "linux", reason: "Linux required", entity_revision: 7 }
    })
  )
})

it.each([
  ["run_again", "Run again"],
  ["retry_implementation", "Retry implementation"]
])("keeps guidance on the chosen %s operation", async (key, label) => {
  const { posts } = show(key)
  fireEvent.change(await screen.findByRole("textbox", { name: "Feedback" }), { target: { value: "Use the new fixture" } })
  fireEvent.click(screen.getByRole("button", { name: label }))
  await waitFor(() =>
    expect(posts).toContainEqual({ path: `/api/v1/app/jobs/42/${key}`, body: expect.objectContaining({ retry_context: "Use the new fixture" }) })
  )
})
