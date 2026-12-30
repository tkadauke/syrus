import { mkdir, readFile, writeFile } from "node:fs/promises"
import path from "node:path"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { home } from "../spec/support/localBackend"
import { command } from "../spec/support/dockerProcess"
import { writeImageRetention } from "../electron/installer/imageRetention"

const stateDir = path.join(home, ".syrus", "local")
const previous = "ghcr.io/tkadauke/syrus-backend:0.1.1"
const lifecycle = await import("../electron/installer/backendLifecycle")

const pin = "ghcr.io/tkadauke/syrus-backend:0.1.2"
const retentionFile = path.join(stateDir, "image-retention.json")

describe("retiring a kept previous image at launch", () => {
  beforeEach(async () => {
    await mkdir(stateDir, { recursive: true })
    vi.stubGlobal("fetch", async () => ({ ok: true }))
    command.mockImplementation(async (_binary, args) => {
      if (args[0] === "images") return { stdout: [pin, previous].join("\n"), stderr: "" }
      return { stdout: args[0] === "docker" ? "docker" : "", stderr: "" }
    })
    await writeFile(path.join(stateDir, ".env"), `SYRUS_IMAGE=${pin}\n`, "utf8")
  })

  const imageCommands = () => command.mock.calls.map(([, args]) => args).filter(([action]) => action === "image" || action === "images")

  it("retires the previous image once its seven days have passed", async () => {
    await writeImageRetention(stateDir, { ref: previous, until: "2020-01-01T00:00:00.000Z" })

    await lifecycle.ensureRunning()

    expect(imageCommands().filter(([, verb]) => verb === "rm")).toEqual([["image", "rm", previous]])
    await expect(readFile(retentionFile, "utf8")).rejects.toMatchObject({ code: "ENOENT" })
  })

  it("keeps the previous image while its retention lasts", async () => {
    const until = new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString()
    await writeImageRetention(stateDir, { ref: previous, until })

    await lifecycle.ensureRunning()

    expect(imageCommands()).toEqual([])
    expect(JSON.parse(await readFile(retentionFile, "utf8"))).toMatchObject({ until })
  })

  it("does nothing at launch when no image is kept", async () => {
    await writeImageRetention(stateDir, null)

    await lifecycle.ensureRunning()

    expect(imageCommands()).toEqual([])
  })
})
