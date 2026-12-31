import os from "node:os"
import path from "node:path"
import { afterEach, describe, expect, it, vi } from "vitest"
import { spawn } from "../spec/support/dockerProcess"
import { home } from "../spec/support/localBackend"

const stateDir = path.join(home, ".syrus", "local")

// The lock open is held until the test releases it, so a cancel can land
// while the driver is still acquiring the install lock.
let holdLock: (() => Promise<void>) | undefined
vi.mock("node:fs/promises", async () => {
  const actual = await vi.importActual<typeof import("node:fs/promises")>("node:fs/promises")
  const open: typeof actual.open = async (...args) => {
    if (args[0] === path.join(stateDir, "install.pid") && args[1] === "wx") await holdLock?.()
    return actual.open(...args)
  }
  const fs = { ...actual, open }
  return { ...fs, default: fs }
})

const { OnboardingDriver } = await import("../electron/installer/installerDriver")

describe("OnboardingDriver cancellation", () => {
  afterEach(async () => {
    holdLock = undefined
    const fs = await vi.importActual<typeof import("node:fs/promises")>("node:fs/promises")
    await fs.rm(stateDir, { recursive: true, force: true })
  })

  // cancelRequested was checked only after the manifest read. A cancel that
  // landed while the install lock was being acquired put the wizard back at
  // Welcome, then the install resumed: it set "local.installing" and spawned
  // an installer nobody would kill.
  it("never spawns an installer after a cancel that lands while the lock is being acquired", async () => {
    const states: string[] = []
    const driver = new OnboardingDriver({ onState: (state) => states.push(state.phase), onLogLine: () => {} })

    let releaseLockOpen!: () => void
    const lockPending = new Promise<void>((entered) => {
      holdLock = () => new Promise<void>((release) => {
        releaseLockOpen = release
        entered()
      })
    })
    const install = driver.startInstall()
    await lockPending
    const cancelled = driver.cancelInstall()
    releaseLockOpen()
    await install
    await cancelled

    expect(spawn).not.toHaveBeenCalled()
    expect(driver.getState().phase).toBe("welcome")
    expect(states).not.toContain("local.installing")
    expect(driver.installRunning()).toBe(false)
    const fs = await vi.importActual<typeof import("node:fs/promises")>("node:fs/promises")
    await expect(fs.stat(path.join(stateDir, "install.pid"))).rejects.toMatchObject({ code: "ENOENT" })
  })

  // A stale lock was broken only when its PID was dead. An install
  // interrupted by a reboot (the case reboot-resume exists for) leaves the
  // installer's PID behind, and after a reboot PIDs are reused: if anything
  // now runs under it, every install was refused as "already running" until
  // someone deleted the file by hand. A lock written before this boot cannot
  // be held by a running process.
  it("breaks a lock written before the last boot even when its PID is in use", async () => {
    const fs = await vi.importActual<typeof import("node:fs/promises")>("node:fs/promises")
    await fs.mkdir(stateDir, { recursive: true })
    const lockPath = path.join(stateDir, "install.pid")
    await fs.writeFile(lockPath, String(process.pid)) // a live PID
    const beforeBoot = new Date(Date.now() - (os.uptime() + 3600) * 1000)
    await fs.utimes(lockPath, beforeBoot, beforeBoot)

    const driver = new OnboardingDriver({ onState: () => {}, onLogLine: () => {} })
    await driver.startInstall()

    expect(driver.getState().phase).toBe("local.installing")
    expect(spawn).toHaveBeenCalledTimes(1)
    spawn.mock.results[0].value.emit("close", 1)
    await driver.cancelInstall()
  })
})
