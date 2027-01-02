import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import schedules from "./schedules"

const task = { type: "scheduled_task", id: "7", revision: "v1" }
const choice = { ...task, label: "Weekly" }
const day = { type: "calendar_day", id: "2030-01-02", revision: "range" }
afterEach(() => vi.restoreAllMocks())

function setup() {
  const harness = actionHarness(schedules)
  onTestFinished(harness.dispose)
  const writes: unknown[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (String(url).endsWith("/discover"))
      return jsonResponse({ rows: schedules.commands(harness.context.snapshot()).map(({ key }) => ({ key, disabled: null })) })
    if (String(url).endsWith("/lookup")) return jsonResponse({ rows: [choice] })
    writes.push(JSON.parse(String(init?.body)))
    return jsonResponse({ completed: true })
  })
  return { ...harness, writes }
}

it("maps all schedule IDs and uses only the exact reviewed current task", async () => {
  const { context, client, search, writes } = setup()
  context.publish({ current: task })
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([355, 356, 357, 358, 359, 360, 361, 362, 363, 364, 365, 366])
  expect(rows.filter((row) => row.flow === "confirmation").flatMap((row) => row.inventory)).toEqual([358, 359, 360, 361, 366])
  const pause = client.prepare(rows.find((row) => row.key === "pause")!)!
  expect(pause.targets).toEqual([task])
  await pause.execute()
  expect(writes).toEqual([])
  expect(await pause.execute(true)).toMatchObject({ status: "completed" })
  expect(writes).toEqual([{ account: 1, command: "pause", target: task }])
})

it("rejects unpicked, replaced, and disabled explicit choices", async () => {
  const { client, context, signal, search, writes } = setup()
  const row = (await search()).find((row) => row.key === "delete")!
  expect(client.prepare(row, undefined, choice)).toBeUndefined()
  const [picked] = await client.lookup(row, "Weekly", signal)
  const stale = client.prepare(row, undefined, picked)!
  const [next] = await client.lookup(row, "Weekly", signal)
  expect(await stale.execute(true)).toBeUndefined()
  const current = client.prepare(row, undefined, next)!
  context.update({ ...scope, plugins: [] })
  expect(await current.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
  expect(writes).toEqual([])
})

it("offers 553 only with Calendar and retires a follow-up when the event changes", async () => {
  const { context, search, client } = setup()
  context.publish({ current: day })
  expect((await search()).some((row) => row.key === "followUp")).toBe(false)
  context.update({ ...scope, plugins: [...scope.plugins, "calendar"] })
  const focus = { type: "calendar_event", id: "event", revision: "2030-01-04T09:00:00Z" }
  context.publish({ current: day, focus })
  const row = (await search()).find((row) => row.inventory.includes(553))!
  const prepared = client.prepare(row)!
  expect(prepared.targets).toEqual([focus])
  context.publish({ focus: { ...focus, revision: "b" } })
  expect(await prepared.execute()).toBeUndefined()
})

it("uses one selected schedule and never narrows a mixed selection", async () => {
  const { context, client, search } = setup()
  context.publish({ selection: [task] })
  const row = (await search()).find((row) => row.key === "run")!
  expect(client.prepare(row)!.targets).toEqual([task])
  context.publish({ selection: [task, day] })
  expect((await search()).some((row) => row.key === "run")).toBe(false)
})
