import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import { afterAll, beforeEach, expect, vi } from "vitest"
import { resolveChannel, stackIdentity } from "../../electron/channel"

export const home = mkdtempSync(path.join(tmpdir(), "syrus-desktop-"))

// Root Vitest has no electron-store. Substitute its settings boundary while
// retaining the real channel selection and paths under a disposable home.
vi.mock("electron", () => ({ app: { getAppPath: () => "/app", isPackaged: false }, dialog: {}, shell: {} }))
vi.mock("../../electron/settings.js", () => {
  const currentChannel = () => resolveChannel({ env: process.env.SYRUS_CHANNEL })
  const currentStackIdentity = () => stackIdentity(currentChannel(), home)
  return {
    currentChannel,
    currentStackIdentity,
    localStateDir: () => currentStackIdentity().stateDir,
    getBackendMode: () => "local",
    getLocalInstall: () => null,
    saveBackendConfig: vi.fn(),
    setOnboardingResumeLocal: vi.fn()
  }
})

beforeEach(async () => {
  vi.stubEnv("SYRUS_CHANNEL", "stable")
  const { currentStackIdentity } = await import("../../electron/settings")
  expect(currentStackIdentity().stateDir).toBe(path.join(home, ".syrus", "local"))
  expect(currentStackIdentity().credentialsFile).toBe(path.join(home, ".syrus", "credentials"))
})

afterAll(() => {
  vi.unstubAllEnvs()
  rmSync(home, { recursive: true, force: true })
})
