import { mkdir, writeFile } from "node:fs/promises"
import path from "node:path"
import { describe, expect, it } from "vitest"
import { home } from "../spec/support/localBackend"
import { command, spawn } from "../spec/support/dockerProcess"

const { OnboardingDriver } = await import("../electron/installer/installerDriver")

describe("OnboardingDriver precheck", () => {
  // precheck awaits several probes (the daemon probe alone can take seconds)
  // and then sets the wizard state or starts the install outright. It never
  // re-checked that it was still current, so "Run Setup Again…" (reset) while
  // it ran was overridden by the stale result, which went on to install.
  it("drops its result when the wizard was reset while it probed", async () => {
    // An owned stack with a healthy daemon would proceed directly to installation.
    const stateDir = path.join(home, ".syrus", "local")
    await mkdir(stateDir, { recursive: true })
    await writeFile(path.join(stateDir, ".env"), "SYRUS_PORT=3000\n")
    let answerDaemon!: () => void
    const probing = new Promise<void>((entered) => {
      command.mockImplementation(async (_binary, args) => {
        if (args[0] === "info") {
          await new Promise<void>((release) => {
            answerDaemon = release
            entered()
          })
        }
        return { stdout: args[0] === "docker" ? "docker" : "", stderr: "" }
      })
    })
    const phases: string[] = []
    const driver = new OnboardingDriver({ onState: (state) => phases.push(state.phase), onLogLine: () => {} })

    const precheck = driver.precheck()
    await probing
    expect(phases).toContain("local.precheck")
    driver.reset()
    answerDaemon()
    await precheck

    expect(driver.getState().phase).toBe("welcome")
    expect(phases.at(-1)).toBe("welcome")
    expect(spawn).not.toHaveBeenCalled()
    expect(driver.installRunning()).toBe(false)
  })
})
