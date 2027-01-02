import { expect, it, vi } from "vitest"
import { postJson } from "@app/api/client"
import { loadPluginLocales } from "@app/i18n"
import recovery from "./recovery"

vi.mock("@app/api/client", async (original) => ({ ...(await original<typeof import("@app/api/client")>()), postJson: vi.fn() }))

it("rechecks plugin access before opening the protected permission reset", async () => {
  await loadPluginLocales("syrus_dev")
  const [row] = recovery.commands()
  expect(row).toMatchObject({ inventory: [697], label: "Reset permission factory", flow: "protected" })
  vi.mocked(postJson).mockResolvedValue({ rows: [] })
  expect(
    await row.handoff({
      id: "syrus_dev.recovery.reset_permission_factory",
      context: { account: 1, plugins: ["syrus_dev"], accessVersion: "1", selection: [], route: "/admin" },
      signal: new AbortController().signal,
      targets: []
    })
  ).toEqual({ status: "cancelled" })
})

it("discovers the protected reset only while its owner is enabled", async () => {
  await import("@app/builtInPluginContributions")
  const { providers } = await import("@app/actions/providers")
  const find = (plugins: string[]) => providers(plugins).find(({ id }) => id === "syrus_dev.recovery")
  expect(find([])).toBeUndefined()
  const loaded = await find(["syrus_dev"])?.load()
  expect(loaded?.default).toBe(recovery)
  expect(find([])).toBeUndefined()
})
