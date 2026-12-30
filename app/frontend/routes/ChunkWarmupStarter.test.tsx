import { render as renderElement } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import type { ReactElement } from "react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { StartupRenderMarker } from "../lib/StartupRenderMarker"
import { chunkWarmup, FOREGROUND_QUIET_MS } from "../lib/chunkWarmup"
import { appendBootstrapScript } from "../test/app/bootstrap"
import { ChunkWarmupStarter } from "./ChunkWarmupStarter"
import { ADMIN_CHUNK_GROUP, routeChunks } from "./routeChunks"

const idle: Array<() => void> = []

function render(element: ReactElement, user: { admin: boolean } | null, queryClient = new QueryClient()) {
  const script = appendBootstrapScript({ v: 1, current_user: user })
  try {
    return renderElement(<QueryClientProvider client={queryClient}>{element}</QueryClientProvider>)
  } finally {
    script.remove()
  }
}

beforeEach(() => {
  vi.stubGlobal("requestIdleCallback", (callback: () => void) => idle.push(callback))
})

afterEach(() => {
  chunkWarmup.clearWarmupState()
  for (const callback of idle.splice(0)) callback()
  vi.useRealTimers()
  vi.unstubAllGlobals()
  vi.unstubAllEnvs()
  delete window.SyrusStartupDiagnostics
})

describe("ChunkWarmupStarter", () => {
  it("starts warm-up only after the startup marker records react_commit", ({ onTestFinished }) => {
    const milestones: string[] = []
    window.SyrusStartupDiagnostics = { mark: (milestone: string) => milestones.push(milestone) }
    onTestFinished(
      chunkWarmup.subscribe(() => {
        if (chunkWarmup.snapshot().queue.length) milestones.push("warmup")
      })
    )

    render(
      <>
        <StartupRenderMarker />
        <ChunkWarmupStarter />
      </>,
      { admin: true }
    )

    expect(milestones).toContain("react_commit")
    expect(milestones.indexOf("warmup")).toBeGreaterThan(milestones.indexOf("react_commit"))
    const { queue } = chunkWarmup.snapshot()
    for (const route of Object.values(routeChunks)) expect(queue).toContain(route.warmupId)
  })

  it("leaves admin pages cold for non-admins", () => {
    render(<ChunkWarmupStarter />, { admin: false })

    const { entries, queue } = chunkWarmup.snapshot()
    const routes = new Set(Object.values(routeChunks).map((route) => route.warmupId))
    expect(queue).not.toContain(routeChunks.adminOverview.warmupId)
    for (const entry of entries.filter((entry) => routes.has(entry.id))) {
      if (entry.group === ADMIN_CHUNK_GROUP) expect(queue).not.toContain(entry.id)
      else expect(queue).toContain(entry.id)
    }
  })

  it.each(["query", "mutation"])("yields to an in-flight %s and resumes after it finishes", async (kind) => {
    vi.useFakeTimers({ toFake: ["Date", "setTimeout", "clearTimeout"] })
    const client = new QueryClient()
    const id = `test:${kind}`
    // Run a local loader ahead of the route imports when the browser goes idle.
    chunkWarmup.register(id, async () => ({}), { priority: -1 })
    render(<ChunkWarmupStarter />, { admin: false }, client)

    let finish!: () => void
    const pending = new Promise<void>((resolve) => {
      finish = resolve
    })
    const request =
      kind === "query"
        ? client.fetchQuery({ queryKey: ["page-data"], queryFn: () => pending.then(() => "done") })
        : client
            .getMutationCache()
            .build(client, { mutationFn: () => pending })
            .execute(undefined)

    await vi.advanceTimersByTimeAsync(FOREGROUND_QUIET_MS)
    expect(idle).not.toHaveLength(0)
    idle.shift()!()
    expect(chunkWarmup.snapshot().queue).toContain(id)
    expect(chunkWarmup.snapshot().loading).toBeNull()

    finish()
    await request
    await vi.advanceTimersByTimeAsync(FOREGROUND_QUIET_MS)
    expect(idle).not.toHaveLength(0)
    idle.shift()!()
    expect(chunkWarmup.snapshot().loading).toBe(id)
    await vi.waitFor(() => expect(chunkWarmup.isLoaded(id)).toBe(true))
  })

  it("warms nothing for a signed-out visitor", () => {
    render(<ChunkWarmupStarter />, null)

    expect(chunkWarmup.snapshot().queue).toEqual([])
    expect(chunkWarmup.snapshot().pauseReasons).toContain("signed_out")
  })

  it("skips warm-up against the Vite dev server", () => {
    vi.stubEnv("MODE", "development")
    render(<ChunkWarmupStarter />, { admin: true })

    expect(chunkWarmup.snapshot().queue).toEqual([])
    expect(chunkWarmup.snapshot().pauseReasons).toContain("dev_server")
  })
})
