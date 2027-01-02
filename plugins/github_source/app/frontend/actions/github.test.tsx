import { fireEvent, screen, within } from "@testing-library/react"
import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { postJson } from "@app/api/client"
import provider from "./github"
vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))
const selection = [8, 12].map((number) => ({ type: "githubIssue", id: "4:" + number, revision: "v1" }))
it("owns all source commands and drops prepared issues when disabled", async () => {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const { context, search, client } = harness
  expect(provider.commands({ ...scope, selection }).flatMap((c) => c.inventory)).toEqual([238, 241, 247, 271, 272, 273, 274, 275, 276])
  vi.mocked(postJson).mockImplementation(async (path, body) => {
    if (path.endsWith("/discover")) return { rows: (body as { provider: string }).provider === "action_library.loans" ? [{ key: "closeSelected" }] : [] }
    return { message: "ok" }
  })
  context.publish({ selection })
  expect(await search()).toEqual([])
  context.update({ ...scope, plugins: [...scope.plugins, "github_source"] })
  context.publish({ selection })
  const [row] = await search()
  const prepared = client.prepare(row)!
  context.update(scope)
  expect(await prepared.execute(true)).toBeUndefined()
  expect(postJson).not.toHaveBeenCalledWith(expect.stringMatching(/bulk$/), expect.anything(), expect.anything())
  context.update({ ...scope, plugins: [...scope.plugins, "github_source"] })
  context.publish({ selection })
  expect(await client.prepare((await search())[0])?.execute(true)).toMatchObject({ status: "completed" })
  expect(postJson).toHaveBeenCalledWith(
    "/api/v1/app/repositories/4/issues/bulk",
    expect.objectContaining({ issue_numbers: [8, 12], action_targets: selection, bulk_action: "close" }),
    expect.anything()
  )
})

it.each(["copy", "discuss", "clone"])("uses the revalidated GitHub repository for %s", async (key) => {
  const { context, search, client, dispose } = actionHarness(provider)
  onTestFinished(dispose)
  context.update({ ...scope, plugins: [...scope.plugins, "github_source"] })
  const repository = { type: "repository", id: "4", revision: "r2", label: "acme/widgets" }
  const issue = { ...selection[0], label: "acme/widgets#8 Fix rendering" }
  context.publish({ current: repository, selection: [selection[0]] })
  const writeText = vi.fn()
  vi.stubGlobal("navigator", { clipboard: { writeText } })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  vi.mocked(postJson)
    .mockReset()
    .mockImplementation(async (path, body) => {
      if (path.endsWith("/discover")) return { rows: (body as { provider: string }).provider === "action_library.loans" ? [{ key }] : [] }
      if (path.endsWith("/lookup")) return { rows: [key === "clone" ? repository : issue] }
      return { redirect_to: "#created" }
    })
  const [row] = await search()
  const prepared = client.prepare(row, "What do we need to change?")!
  await prepared.execute()
  if (key === "discuss") {
    expect(postJson).toHaveBeenCalledWith("/api/v1/app/chats", {
      repository_id: "4",
      chat_message: { text: "https://github.com/acme/widgets/issues/8\n\nWhat do we need to change?" }
    })
  } else {
    expect(writeText).toHaveBeenCalledWith(key === "copy" ? "https://github.com/acme/widgets/issues/8" : "https://github.com/acme/widgets.git")
  }
})

it.each(["delegate", "delegateSelected"])("reviews the trigger label and all targets before %s", async (key) => {
  const { context, search, client, dispose, signal } = actionHarness(provider)
  onTestFinished(dispose)
  context.update({ ...scope, plugins: [...scope.plugins, "github_source"] })
  const bulk = key === "delegateSelected"
  const targets = bulk ? selection : selection.slice(0, 1)
  if (bulk) context.publish({ selection })
  const issues = targets.map((target) => ({ number: Number(target.id.split(":")[1]), title: "Example" }))
  const writes: unknown[] = []
  vi.mocked(postJson)
    .mockReset()
    .mockImplementation(async (path, body) => {
      if (path.endsWith("/discover")) return { rows: (body as { provider: string }).provider === "action_library.loans" ? [{ key }] : [] }
      if (path.endsWith("/lookup")) return { rows: [{ ...targets[0], label: "acme/widgets#8 Example" }] }
      if (path.endsWith("/review")) return { slug: "acme/widgets", trigger_label: "triage", issues }
      writes.push(body)
      return { message: "ok" }
    })
  for (const approve of [false, true]) {
    const [row] = await search()
    const choice = bulk ? undefined : (await client.lookup(row, "Example", signal))[0]
    const result = client.prepare(row, undefined, choice)!.execute()
    const dialog = within(await screen.findByRole("dialog"))
    expect(dialog.getByText("acme/widgets")).toBeTruthy()
    for (const issue of issues) expect(dialog.getByText("#" + issue.number + " Example")).toBeTruthy()
    const input = dialog.getByRole("textbox")
    fireEvent.change(input, { target: { value: "wrong" } })
    expect(dialog.getByRole("button", { name: "Review" })).toBeDisabled()
    fireEvent.change(input, { target: { value: "triage" } })
    fireEvent.click(dialog.getByRole("button", { name: "Review" }))
    expect(writes).toEqual([])
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: approve ? /Delegate/ : "Cancel" }))
    expect(await result).toMatchObject({ status: approve ? "handoff" : "cancelled" })
  }
  expect(writes).toEqual([
    expect.objectContaining({
      trigger_label: "triage",
      action_targets: targets.map((target) => expect.objectContaining(target)),
      ...(bulk ? { issue_numbers: [8, 12], bulk_action: "delegate" } : { issue_number: 8 })
    })
  ])
})
