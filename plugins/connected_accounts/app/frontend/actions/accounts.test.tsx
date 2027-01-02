import { expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import accounts from "./accounts"

it("exposes only dedicated account screens and cancels prepared work when disabled", async () => {
  const commands = accounts.commands()
  expect(commands.flatMap((command) => command.inventory)).toEqual([643, 644, 645])
  expect(commands.every((command) => command.flow === "protected")).toBe(true)
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ rows: commands.map(({ key }) => ({ key })) }))
  const { context, search, client, dispose } = actionHarness(accounts)
  onTestFinished(() => {
    dispose()
    fetch.mockRestore()
  })
  const own = async () => (await search()).filter((row) => row.id.startsWith("action_library."))
  expect(await own()).toEqual([])
  context.update({ ...scope, plugins: [...scope.plugins, "connected_accounts"] })
  const row = (await own()).find((row) => row.key === "add_account")!
  const prepared = client.prepare(row)!
  context.update(scope)
  expect(await prepared.execute()).toBeUndefined()
  expect(await own()).toEqual([])
})
