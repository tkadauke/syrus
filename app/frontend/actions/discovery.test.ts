import { expect, it, onTestFinished, vi } from "vitest"
import { registerActionModules } from "../builtInPluginContributions"
import { chunkWarmup } from "../lib/chunkWarmup"
import { providers } from "./providers"
import type { ActionModule } from "./types"

it("keeps auto-discovered actions out of background warm-up until their owner is enabled and requested", async () => {
  const path = "../../plugins/library_fixture/app/frontend/actions/books.tsx"
  const load = vi.fn(async (): Promise<ActionModule> => ({ default: { source: "browser", commands: () => [] } }))
  registerActionModules({ [path]: load })
  onTestFinished(() => chunkWarmup.clearWarmupState())
  chunkWarmup.start({ skipGroups: ["admin"] })
  expect(chunkWarmup.snapshot().queue).not.toContain(`plugin:${path}`)
  expect(providers([]).some((entry) => entry.id === "library_fixture.books")).toBe(false)
  expect(load).not.toHaveBeenCalled()
  const entry = providers(["library_fixture"]).find((item) => item.id === "library_fixture.books")!
  expect((await entry.load()).default.source).toBe("browser")
})
