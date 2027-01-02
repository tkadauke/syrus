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
