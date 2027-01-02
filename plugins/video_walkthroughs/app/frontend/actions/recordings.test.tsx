import { renderHook } from "@testing-library/react"
import { expect, it, onTestFinished, vi } from "vitest"
import "@app/builtInPluginContributions"
import { actionHarness, scope } from "@app/actions/testing"
import { useWalkthroughActions } from "@app/routes/chat/walkthroughActions"
import { jsonResponse } from "@app/testSupport"

it("hands 442 to the chat recorder after approval and retries only the chosen failed recording for 443", async () => {
  vi.stubGlobal("MediaRecorder", class {})
  vi.stubGlobal("navigator", Object.create(navigator, { mediaDevices: { value: { getDisplayMedia: vi.fn() } } }))
  const start = vi.fn(),
    retried = vi.fn()
  const { rerender } = renderHook((busy: boolean) => useWalkthroughActions({ chatId: 8, busy, start, retried, retryPath: "/retry/:id" }), {
    initialProps: false
  })
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  const { context, client, signal } = harness
  const search = async () => (await harness.search()).filter((row) => row.id.startsWith("video_walkthroughs.recordings."))
  context.update({ ...scope, plugins: ["video_walkthroughs"] })
  context.publish({ current: { type: "chat", id: "8", revision: "ready" } })
  const requests: string[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = String(input)
    if (url.endsWith("/discover")) return jsonResponse({ rows: [{ key: "record" }, { key: "retry" }] })
    if (url.endsWith("/lookup")) return jsonResponse({ rows: [{ id: "15", type: "walkthrough", label: "Checkout", revision: "v1" }] })
    requests.push(url)
    return jsonResponse({})
  })
  const rows = await search()
  expect(rows.map((row) => [row.label, ...row.inventory])).toEqual([
    ["Record walkthrough", 442],
    ["Retry recording", 443]
  ])
  const record = client.prepare(rows[0])!
  await record.execute()
  expect(start).not.toHaveBeenCalled()
  await record.execute(true)
  expect(start).toHaveBeenCalledOnce()
  rerender(true)
  expect((await search()).every((row) => !!row.disabled)).toBe(true)
  rerender(false)
  const [, retry] = await search()
  const [choice] = await client.lookup(retry, "", signal)
  const attempt = client.prepare(retry, null, choice)!
  await attempt.execute()
  expect(requests).toEqual([])
  await attempt.execute(true)
  expect(requests).toEqual(["/retry/15"])
  expect(retried).toHaveBeenCalledWith(15)
  const stale = client.prepare((await search())[0])!
  context.update({ ...scope, plugins: [] })
  expect(await stale.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
})
