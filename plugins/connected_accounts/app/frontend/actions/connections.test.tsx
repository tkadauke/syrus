import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import "@app/builtInPluginContributions"
import connections from "./connections"

it("discovers connection commands only while enabled and retires pending confirmations", async () => {
  const { client, context, search, signal, dispose } = actionHarness({ source: "browser", commands: () => [] })
  context.update({ ...scope, plugins: ["connected_accounts"] })
  onTestFinished(dispose)
  const target = { type: "connection", id: "9", revision: "3", label: "Work" }
  const writes: string[] = []
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url, options) => {
    const body = JSON.parse(String(options?.body ?? "{}"))
    if (String(url).endsWith("/discover"))
      return jsonResponse({
        rows: body.provider === "connected_accounts.connections" ? connections.commands(context.snapshot()).map(({ key }) => ({ key })) : []
      })
    if (String(url).endsWith("/lookup")) return jsonResponse({ rows: [target] })
    writes.push(String(url))
    return jsonResponse({})
  })
  onTestFinished(() => fetch.mockRestore())
  expect((await search()).flatMap((row) => row.inventory)).toEqual([504, 505, 506, 507, 508, 509])
  const [row] = await search("Disconnect account")
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, null, choice)!
  expect(await prepared.execute()).toBeUndefined()
  context.update({ ...scope, plugins: [] })
  expect(await prepared.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
  expect(writes).toEqual([])
  context.update({ ...scope, plugins: ["connected_accounts"] })
  context.publish({ current: target })
  const [current] = await search("Disconnect account")
  expect(current.target).toBe("current")
  expect(await client.prepare(current)!.execute(true)).toMatchObject({ status: "completed" })
  expect(writes).toEqual([expect.stringContaining("/connected_accounts/accounts/9?")])
})

it.each(["edit", "rotatePersonal"])("preserves the selected connection through the %s handoff", async (key) => {
  const { client, context, search, signal, dispose } = actionHarness({ source: "browser", commands: () => [] })
  context.update({ ...scope, plugins: ["connected_accounts"] })
  onTestFinished(dispose)
  const target = { type: "connection", id: "12", revision: "original", label: "Work" }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url, options) => {
    const body = JSON.parse(String(options?.body))
    if (body.provider !== "connected_accounts.connections") return jsonResponse({ rows: [] })
    return jsonResponse({ rows: String(url).endsWith("/discover") ? [{ key }] : [target] })
  })
  onTestFinished(() => fetch.mockRestore())
  const [row] = await search()
  const [choice] = await client.lookup(row, "", signal)
  const assign = vi.fn()
  vi.stubGlobal("window", Object.create(window, { location: { value: { assign } } }))
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  expect(await client.prepare(row, null, choice)!.execute()).toEqual({ status: "handoff" })
  const url = new URL(assign.mock.calls[0][0], "https://example.org")
  expect(url.pathname).toBe("/settings/connected_accounts")
  expect(Object.fromEntries(url.searchParams)).toEqual({ action: key, target: "12", action_account: "1", action_revision: "original" })
})
