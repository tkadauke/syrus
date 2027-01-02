import { fireEvent, screen, waitFor } from "@testing-library/react"
import { expect, it, onTestFinished, vi } from "vitest"
import { getJson, patchJson, postJson, postForm, deleteJson } from "../../api/client"
import { actionHarness, scope } from "../testing"
import type { Context } from "../types"
import provider from "./jobCollaboration"
import "../../routes/jobDetail/actions/JobActionDialog"

vi.mock("../../api/client", async (original) => ({
  ...(await original<typeof import("../../api/client")>()),
  postJson: vi.fn(),
  patchJson: vi.fn(),
  postForm: vi.fn(),
  deleteJson: vi.fn(),
  getJson: vi.fn()
}))

const target = { type: "job", id: "84", revision: "7" }
const context: Context = { ...scope, current: target, selection: [] }

function setup(key: string, options = {}, explicit = false) {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(() => {
    harness.dispose()
    vi.resetAllMocks()
  })
  harness.context.publish({ current: explicit ? undefined : target })
  vi.mocked(postJson).mockImplementation(async (path, body) => {
    if (path.endsWith("/discover")) return { rows: (body as { provider: string }).provider === "core.jobCollaboration" ? [{ key }] : [] }
    if (path.endsWith("/lookup")) return { rows: [{ ...target, label: "Job example" }] }
    if (path.endsWith("/options")) return { slug: "JOB-84", title: "Example", ...options }
    return { message: "Saved" }
  })
  return harness
}

it("covers every collaboration and planning ID once and preserves review and dedicated flows", () => {
  const commands = provider.commands(context)
  expect(commands.flatMap((c) => c.inventory).sort((a, b) => a - b)).toEqual([...Array.from({ length: 25 }, (_, i) => 121 + i), 541, 542, 543, 544, 545, 546])
  expect(commands.filter((c) => c.flow === "protected").flatMap((c) => c.inventory)).toEqual([145, 546])
  expect(commands.filter((c) => c.flow.includes("confirmation")).flatMap((c) => c.inventory)).toEqual([134, 136, 137, 138, 140, 143, 542, 543, 545])
  for (const command of commands) {
    expect(command.label).not.toContain("collaboration.")
    expect(command.target).toBe("current")
  }
  for (const command of provider.commands({ ...context, selection: [target] })) expect(command.eligible(context)).toBe(false)
})

it.each([
  ["identifier", "Copy identifier", "JOB-84"],
  ["link", "Copy job link", window.location.origin + "/jobs/84"]
])("requires an explicit returned Job and copies its %s", async (key, label, expected) => {
  const writeText = vi.fn()
  const previous = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
  onTestFinished(() => {
    if (previous) Object.defineProperty(navigator, "clipboard", previous)
    else Reflect.deleteProperty(navigator, "clipboard")
  })
  const { client, signal, search } = setup(key, {}, true)
  const [row] = await search(label)
  expect(client.prepare(row)).toBeUndefined()
  const [choice] = await client.lookup(row, "84", signal)
  expect(client.prepare(row, null, { ...choice, id: "90" })).toBeUndefined()
  expect(await client.prepare(row, null, choice)!.execute()).toMatchObject({ status: "completed" })
  expect(writeText).toHaveBeenCalledWith(expected)
})

it("shows current priority, supports backing out of urgent and applies the chosen priority to the original Job", async () => {
  vi.mocked(patchJson).mockResolvedValue({})
  const { client, search } = setup("priority", {
    choices: [
      ["urgent", "urgent"],
      ["high", "high"],
      ["medium", "medium"]
    ],
    current: "medium"
  })
  const [row] = await search("priority")
  const result = client.prepare(row)!.execute()
  expect(await screen.findByRole("button", { name: /Medium/ })).toBeDisabled()
  fireEvent.click(screen.getByRole("button", { name: "Urgent" }))
  fireEvent.click(screen.getByRole("button", { name: "Back" }))
  expect(patchJson).not.toHaveBeenCalled()
  fireEvent.click(screen.getByRole("button", { name: "High" }))
  expect(await result).toMatchObject({ status: "completed", invalidate: expect.arrayContaining(["jobs"]) })
  expect(patchJson).toHaveBeenCalledWith(expect.stringMatching(/^\/api\/v1\/app\/jobs\/84\/priority\?.*action_revision=7/), { priority: "high" })
})

it("cancels a reviewed replacement on context change without sending a write", async () => {
  const { client, search, context } = setup("replace", { choices: [[12, "New job"]], removals: [[5, "Previous job"]] })
  const [row] = await search("replace")
  const prepared = client.prepare(row)!
  expect(await prepared.execute()).toBeUndefined()
  const result = prepared.execute(true)
  fireEvent.change(await screen.findByRole("combobox"), { target: { value: "5" } })
  fireEvent.click(screen.getByRole("button", { name: "New job" }))
  expect(screen.getByText(/Previous job.*New job/)).toBeVisible()
  context.update({ ...scope, account: 9 })
  expect(await result).toBeUndefined()
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(vi.mocked(postJson).mock.calls.some(([path]) => path.endsWith("/planning"))).toBe(false)
})

it.each(["plan", "unland"])("shows %s without starting a reversal on dismiss", async (key) => {
  vi.mocked(getJson).mockResolvedValue({
    subject: "JOB-84",
    commits: ["abc123"],
    files: ["report.txt"],
    dependents: [],
    deployment_stages: {},
    graders: [],
    warnings: []
  })
  const { client, search } = setup(key)
  const [row] = await search()
  const result = client.prepare(row)!.execute()
  await waitFor(() => expect(screen.getByText(/report.txt/)).toBeVisible())
  fireEvent.click(screen.getByRole("button", { name: key === "plan" ? "Done" : "Cancel" }))
  expect(await result).toMatchObject({ status: key === "plan" ? "completed" : "cancelled" })
  expect(vi.mocked(postJson).mock.calls.some(([path]) => path.includes("/unland"))).toBe(false)
})

it.each([
  ["discussion", "Start discussion", "start_chat", "message"],
  ["feedback", "Give feedback", "chat_feedback", "body"],
  ["failure", "Explain failure", "start_chat", "message"],
  ["addTag", "Add tag", "tags", "tag_name"]
])("submits %s to the chosen Job", async (key, label, path, field) => {
  const { client, search } = setup(key, { run: 17 })
  const [row] = await search(label)
  const result = client.prepare(row)!.execute()
  const input = await screen.findByRole("textbox", { name: label })
  if (key === "failure") expect((input as HTMLTextAreaElement).value).toContain("RUN-17")
  fireEvent.change(input, { target: { value: "Check scheduling" } })
  fireEvent.click(screen.getByRole("button", { name: label }))
  expect(await result).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith(
    expect.stringContaining("/jobs/84/" + path + "?"),
    expect.objectContaining({ [field]: "Check scheduling" }),
    expect.any(AbortSignal)
  )
})

it.each([
  ["removeTag", "tags"],
  ["removeDependency", "dependencies"],
  ["removeEpicDependency", "epic_dependencies"],
  ["detach", "attachments"]
])("removes only the selected %s item", async (key, path) => {
  vi.mocked(deleteJson).mockResolvedValue({})
  const { client, search } = setup(key, {
    choices: [
      [14, "First"],
      [22, "Second"]
    ]
  })
  const [row] = await search()
  const result = client.prepare(row)!.execute(true)
  fireEvent.click(await screen.findByRole("button", { name: "Second" }))
  if (row.flow === "form-confirmation") {
    expect(deleteJson).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole("button", { name: row.label }))
  }
  expect(await result).toMatchObject({ status: "completed" })
  expect(deleteJson).toHaveBeenCalledWith(expect.stringContaining("/jobs/84/" + path + "/22?"))
})

it("posts selected files using the Job upload form", async () => {
  vi.mocked(postForm).mockResolvedValue({})
  const { client, search } = setup("attach")
  const [row] = await search("Attach files")
  const result = client.prepare(row)!.execute()
  const file = new File(["report"], "report.txt")
  fireEvent.change(await screen.findByLabelText("Attach files", { selector: "input" }), { target: { files: [file] } })
  fireEvent.click(screen.getByRole("button", { name: row.label }))
  expect(await result).toMatchObject({ status: "completed" })
  expect(vi.mocked(postForm).mock.lastCall?.[1].get("job_attachment[files][]")).toBe(file)
})

it("requires an explicit decision on the dedicated reference movement screen", async () => {
  const summary = "work / topic → upstream / intake"
  const { client, search } = setup("move", { summary })
  const [row] = await search("Move reference")
  const result = client.prepare(row)!.execute()
  expect(await screen.findByText(summary)).toBeVisible()
  expect(vi.mocked(postJson).mock.calls.some(([path]) => path.includes("ref_movement_actions"))).toBe(false)
  fireEvent.click(screen.getByRole("button", { name: "Send upstream" }))
  expect(await result).toMatchObject({ status: "handoff" })
  expect(postJson).toHaveBeenCalledWith(
    expect.stringContaining("/jobs/84/ref_movement_actions?"),
    { action_name: "send_job_upstream", review: summary },
    expect.any(AbortSignal)
  )
})

it.each(["assignEpic", "addDependency", "addEpicDependency", "track"])("submits the chosen %s relationship after applicable review", async (key) => {
  const { client, search } = setup(key, { choices: [["17", "Destination"]] })
  const [row] = await search()
  const result = client.prepare(row)!.execute(true)
  fireEvent.click(await screen.findByRole("button", { name: "Destination" }))
  if (key === "track") fireEvent.click(screen.getByRole("button", { name: row.label }))
  expect(await result).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith(
    "/api/v1/app/jobs/84/collaboration/planning",
    expect.objectContaining({ target, command: key, value: "17" }),
    expect.any(AbortSignal)
  )
})

it.each([
  ["provider", "provider_setting", "job_provider_setting"],
  ["stack", "stack_base", "stack_base"],
  ["owner", "owner", "owner_user_id"]
])("saves the chosen %s through its product workflow", async (key, path, field) => {
  vi.mocked(patchJson).mockResolvedValue({})
  const { client, search } = setup(key, { choices: [["12", "Alternative"]] })
  const [row] = await search()
  const result = client.prepare(row)!.execute(true)
  fireEvent.click(await screen.findByRole("button", { name: /Alternative/ }))
  if (key === "stack") fireEvent.click(screen.getByRole("button", { name: row.label }))
  expect(await result).toMatchObject({ status: "completed" })
  expect(patchJson).toHaveBeenCalledWith(expect.stringContaining("/jobs/84/" + path + "?"), { [field]: "12" })
})

it("uses the pending question for this Job and submits the selected answer", async () => {
  const questions = [
    { id: 91, job_id: 84, questions: [{ question: "Proceed?", options: ["Yes", "No"], multiple: false }] },
    { id: 92, job_id: 85, questions: [{ question: "Other job?", options: ["Yes", "No"], multiple: false }] }
  ]
  vi.mocked(getJson).mockResolvedValue({ questions })
  const { client, search } = setup("answer")
  const [row] = await search()
  const result = client.prepare(row)!.execute()
  fireEvent.click(await screen.findByText("Yes"))
  expect(await result).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith(expect.stringContaining("/agent_questions/91/answer?"), { answers: ["Yes"] }, expect.any(AbortSignal))
})
