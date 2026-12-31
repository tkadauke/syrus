import { EventEmitter } from "node:events"
import { PassThrough } from "node:stream"
import { afterEach, vi } from "vitest"

// Docker discovery and commands run through promisified execFile. Keep the
// runtime probes real, but never execute Docker on the host.
const { command, spawn } = vi.hoisted(() => ({
  command: vi.fn(async (_binary: string, args: string[]) => ({
    stdout: args[0] === "docker" ? "/usr/local/bin/docker" : "",
    stderr: ""
  })),
  spawn: vi.fn(() => Object.assign(new EventEmitter(), {
    pid: 999_999,
    stdout: new PassThrough(),
    stderr: new PassThrough(),
    kill: vi.fn()
  }))
}))

export { command, spawn }

vi.mock("node:child_process", async (importOriginal) => {
  const actual = await importOriginal<typeof import("node:child_process")>()
  const execFile = Object.assign(vi.fn(), {
    [Symbol.for("nodejs.util.promisify.custom")]: command
  })
  const childProcess = { ...actual, execFile, spawn }
  return { ...childProcess, default: childProcess }
})

afterEach(() => {
  command.mockReset()
  spawn.mockReset()
})
