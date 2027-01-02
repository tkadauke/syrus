import { expect, it, onTestFinished, vi } from "vitest"
import { postJson } from "@app/api/client"
import { actionHarness, scope } from "@app/actions/testing"
import { registerActions } from "@app/pluginSdk"
import provider from "./visual"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

it.each([
  [151, "visual_review"],
  [152, "visual_diff"]
] as const)("withdraws %i on disable and starts the chosen Job only on confirmation", async (id, path) => {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const remove = registerActions("browser", "visual", { default: provider })
  if (remove) onTestFinished(remove)
  const writes = vi.fn()
  vi.mocked(postJson).mockImplementation(async (url, body) => {
    if (url.endsWith("/discover")) return { rows: [{ key: "run_" + path }] }
    writes(url, body)
    return { message: "Queued" }
  })
  const job = { type: "job", id: "41", revision: "17" }
  const enabled = { ...scope, plugins: ["browser"] }
  const row = async () => (await harness.search()).find((item) => item.inventory.includes(id))
  expect(await row()).toBeUndefined()
  harness.context.update(enabled)
  harness.context.publish({ current: job })
  const stale = harness.client.prepare((await row())!)!
  harness.context.update(scope)
  expect(await stale.execute(true)).toBeUndefined()
  expect(await row()).toBeUndefined()
  harness.context.update(enabled)
  harness.context.publish({ current: job })
  const prepared = harness.client.prepare((await row())!)!
  expect(await prepared.execute()).toBeUndefined()
  expect(writes).not.toHaveBeenCalled()
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  expect(writes).toHaveBeenCalledWith("/api/v1/app/jobs/41/" + path, { review_action: { ...job, account: 1, provider: "browser.visual" } })
})
