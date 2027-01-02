import "@testing-library/jest-dom/vitest"
import { fireEvent, screen } from "@testing-library/react"
import { beforeEach, expect, it, onTestFinished, vi } from "vitest"
import { getJson, postJson } from "../../api/client"
import { actionHarness, scope } from "../testing"
import type { Target } from "../types"
import provider from "./review"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn(), getJson: vi.fn() }))

const job = { type: "job", id: "51", revision: "7:8:9" }
const run = { type: "run", id: "61", revision: "7:8:9:1:3:1" }
const comment = { type: "feedback", id: "71", revision: "7:8:9:4" }
const commands = provider.commands({ ...scope, selection: [] })
const write = vi.fn()
const clipboard = vi.fn()
let details: Record<string, unknown>

beforeEach(() => {
  vi.clearAllMocks()
  details = {
    job_id: 51,
    run_id: 61,
    workflow_id: 8,
    step_id: 3,
    label: "RUN-61 · prepare",
    comment_id: 71,
    body: "Fix heading",
    branch: "topic",
    artifacts: ["transcript"]
  }
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: clipboard } })
  vi.mocked(postJson).mockImplementation(async (path, body) => {
    if (path.endsWith("/discover")) return { rows: commands.map(({ key }) => ({ key })) }
    if (path.endsWith("/lookup")) return { rows: [{ ...run, label: "Run 61" }] }
    if (path.endsWith("/target")) return details
    write(path, body)
    return { message: "Saved" }
  })
})

async function setup(id: number, focus?: Target) {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  harness.context.publish({ current: job, focus })
  const row = (await harness.search()).find((row) => row.id.startsWith("core.review.") && row.inventory.includes(id))!
  return { ...harness, row }
}

it("discovers exactly the assigned inventory with localized labels and protected handoffs", async () => {
  expect(commands.flatMap((c) => c.inventory)).toEqual(Array.from({ length: 27 }, (_, i) => i + 146).filter((id) => id !== 151 && id !== 152))
  expect(commands.filter((c) => c.flow === "protected").flatMap((c) => c.inventory)).toEqual([155, 156, 157, 168])
  expect(commands.every((c) => c.label && !c.label.includes("review_actions."))).toBe(true)
  expect((await setup(158)).row).toMatchObject({ label: "Copy PR link", group: "Review", target: "current" })
})

it.each([
  [146, "poll_feedback"],
  [147, "check_mergeability"],
  [148, "recheck_pr_checks"],
  [149, "rebase"],
  [150, "retry_pr_ingestion"],
  [153, "workflows/8/retry_step"],
  [154, "workflows/8/push_commits"],
  [155, "workflows/8/force_push_branch"],
  [156, "workflows/8/discard_branch_output"],
  [157, "override_landing_blocker"],
  [160, "runs/61/stop"],
  [161, "resume"],
  [162, "workflows/8/retry_step"],
  [163, "runs/61/diagnose"],
  [169, "pending_feedback/71/apply"],
  [170, "pending_feedback/71/ignore"],
  [171, "pending_feedback/71/replace"],
  [172, "pending_feedback/71/retry"]
] as const)("executes %i against the reviewed owner endpoint", async (id, path) => {
  if (id === 162) Object.assign(details, { guidance: true, consequence: "Restart the preparation step" })
  if (id === 153) Object.assign(details, { graders: ["lint"], batch: "snapshot" })
  const target = id < 160 ? job : id < 169 ? run : comment
  const { client, row } = await setup(id, target === job ? undefined : target)
  const prepared = client.prepare(row)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  const pending = prepared.execute(true)
  if (![146, 147, 148, 160].includes(id)) {
    const button = await screen.findByRole("button", { name: row.label })
    expect(write).not.toHaveBeenCalled()
    if (id === 153) {
      expect(button).toBeDisabled()
      fireEvent.click(screen.getByRole("checkbox"))
    }
    if (id === 157 || id === 171) fireEvent.change(screen.getByRole("textbox"), { target: { value: "Reviewed text" } })
    if (id === 162) {
      expect(screen.getByRole("dialog")).toHaveTextContent("RUN-61 · prepare")
      expect(screen.getByRole("dialog")).toHaveTextContent("Restart the preparation step")
      expect(button).toBeDisabled()
      fireEvent.change(screen.getByRole("textbox", { name: "Instructions for this retry" }), { target: { value: "Use the local cache" } })
    }
    fireEvent.click(button)
  }
  expect(await pending).toMatchObject({ message: "Saved" })
  expect(write).toHaveBeenCalledWith(
    "/api/v1/app/jobs/51/" + path,
    expect.objectContaining({
      review_action: { ...target, account: 1 },
      ...(id === 153 ? { mode: "rerun_graders", batch: "snapshot" } : {}),
      ...(id === 162 ? { retry_context: "Use the local cache" } : {}),
      ...(id === 161 ? { source_run_id: 61 } : {}),
      ...(id === 171 ? { body: "Reviewed text" } : {})
    })
  )
})

it("cancels a dedicated branch decision without sending a write", async () => {
  const { client, row } = await setup(155)
  const result = client.prepare(row)!.execute()
  fireEvent.click(await screen.findByRole("button", { name: "Back" }))
  expect(await result).toEqual({ status: "cancelled" })
  expect(write).not.toHaveBeenCalled()
})

it("rejects a stale focused run instead of falling back to a different run", async () => {
  const { client, row, context } = await setup(160, run)
  const prepared = client.prepare(row)!
  context.publish({ focus: { ...run, id: "62" } })
  expect(await prepared.execute(true)).toBeUndefined()
  expect(write).not.toHaveBeenCalled()
})

it("copies only a resolved link and a selected explicit Run identifier", async () => {
  details.pr_url = "https://github.com/example/project/pull/12"
  const { client, row, search, signal } = await setup(158)
  await client.prepare(row)!.execute()
  expect(clipboard).toHaveBeenCalledWith(details.pr_url)
  const identifier = (await search("Copy run identifier"))[0]
  expect(client.prepare(identifier)).toBeUndefined()
  const [choice] = await client.lookup(identifier, "61", signal)
  await client.prepare(identifier, null, choice)!.execute()
  expect(clipboard).toHaveBeenLastCalledWith("RUN-61")
})

it("copies all transcript pages in sequence without duplicate context rows", async () => {
  const { client, row } = await setup(164, run)
  const base = { run_id: 61, job_id: 51, artifact: "transcript", logs_total_pages: 2, logs_count: 2 }
  const last = { id: 4, sequence: 2, chunk: "end" }
  vi.mocked(getJson)
    .mockResolvedValueOnce({ ...base, logs: [last] })
    .mockResolvedValueOnce({ ...base, logs: [{ id: 3, sequence: 1, chunk: "start" }, last] })
  await client.prepare(row)!.execute()
  expect(clipboard).toHaveBeenCalledWith("start\nend")
})

it("displays the selected Run’s failure evidence without launching another run", async () => {
  details.explanation = "Tests failed in the parser"
  const { client, row } = await setup(167, run)
  const pending = client.prepare(row)!.execute()
  expect(await screen.findByRole("dialog")).toHaveTextContent(String(details.explanation))
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(await pending).toMatchObject({ status: "handoff" })
  expect(write).not.toHaveBeenCalled()
})

it("edits the authenticated viewer's diff preferences in the existing settings modal", async () => {
  const { DEFAULT_REVIEW_DIFF_SETTINGS } = await import("../../api/reviewDiffSettings")
  vi.mocked(getJson).mockResolvedValueOnce({ review_diff_settings: DEFAULT_REVIEW_DIFF_SETTINGS })
  const { client, row } = await setup(159)
  const result = client.prepare(row)!.execute()
  expect(await screen.findByRole("dialog", { name: "Review settings" })).toBeVisible()
  expect(screen.getByLabelText("Line numbers")).toBeChecked()
  fireEvent.click(screen.getByRole("button", { name: "Close" }))
  expect(await result).toMatchObject({ invalidate: ["review_diff_settings"] })
})

it("downloads only the picked artifact from the specific run", async () => {
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  onTestFinished(() => click.mockRestore())
  vi.spyOn(URL, "createObjectURL").mockReturnValue("blob:download")
  onTestFinished(() => {
    vi.restoreAllMocks()
  })
  details.artifacts = ["agent_diff", "step_agent_diff"]
  vi.mocked(getJson).mockResolvedValueOnce({ job_id: 51, run_id: 61, artifact: "step_agent_diff", step_agent_diff: "diff --git a b" })
  const { client, row } = await setup(166, run)
  const result = client.prepare(row)!.execute()
  fireEvent.click(await screen.findByRole("button", { name: "Step diff" }))
  expect(await result).toEqual({ status: "completed" })
  expect(click.mock.instances[0]).toHaveProperty("download", "RUN-61-step_agent_diff.diff")
})

it("offers only exact permitted evidence in the reasoned outcome override form", async () => {
  details.fingerprints = ["recorded"]
  const candidate = {
    job_id: 51,
    workflow_id: 8,
    step_id: 3,
    policy: "ask",
    technically_overridable: true,
    label: "lint",
    candidate_head_sha: "a".repeat(40),
    evidence_digest: "b".repeat(64),
    fingerprint_digest: "recorded"
  }
  vi.mocked(getJson).mockResolvedValueOnce({
    candidates: [candidate, { ...candidate, policy: "deny", label: "denied" }, { ...candidate, step_id: 4, label: "other" }]
  })
  const { client, row } = await setup(168, run)
  const result = client.prepare(row)!.execute()
  const button = await screen.findByRole("button", { name: "Confirm override" })
  expect(screen.queryByText("other")).toBeNull()
  expect(screen.queryByText("denied")).toBeNull()
  expect(button).toBeDisabled()
  fireEvent.change(screen.getByRole("textbox"), { target: { value: "Verified false positive" } })
  fireEvent.click(button)
  await vi.waitFor(() =>
    expect(write).toHaveBeenCalledWith(
      "/api/v1/app/jobs/51/workflow_outcome_overrides",
      expect.objectContaining({ fingerprint_digest: "recorded", reason: "Verified false positive" })
    )
  )
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(await result).toMatchObject({ status: "handoff" })
})
