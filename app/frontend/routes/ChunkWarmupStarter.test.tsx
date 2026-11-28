import { render as renderElement } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import type { ReactElement } from "react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { StartupRenderMarker } from "../lib/StartupRenderMarker"

const startChunkWarmup = vi.fn()
const disableChunkWarmup = vi.fn()
const readInitialBootstrap = vi.fn()

vi.mock("../lib/chunkWarmup", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/chunkWarmup")>()),
  startChunkWarmup: (...args: unknown[]) => startChunkWarmup(...args),
  disableChunkWarmup: (...args: unknown[]) => disableChunkWarmup(...args)
}))
vi.mock("../api/bootstrap", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../api/bootstrap")>()),
  readInitialBootstrap: () => readInitialBootstrap()
}))

const { ChunkWarmupStarter } = await import("./ChunkWarmupStarter")

function render(element: ReactElement, queryClient = new QueryClient()) {
  return renderElement(<QueryClientProvider client={queryClient}>{element}</QueryClientProvider>)
}

afterEach(() => {
  vi.unstubAllEnvs()
  vi.clearAllMocks()
  delete window.SyrusStartupDiagnostics
})

describe("ChunkWarmupStarter", () => {
  it("starts warm-up only after the startup marker records react_commit", () => {
    const order: string[] = []
    window.SyrusStartupDiagnostics = { mark: (milestone: string) => order.push(milestone) }
    readInitialBootstrap.mockReturnValue({ current_user: { admin: true } })
    startChunkWarmup.mockImplementation(() => order.push("warmup"))

    render(
      <>
        <StartupRenderMarker />
        <ChunkWarmupStarter />
      </>
    )

    expect(order.slice(0, 2)).toEqual(["react_commit", "warmup"])
    expect(startChunkWarmup).toHaveBeenCalledWith(expect.objectContaining({ skipGroups: [] }))
  })

  it("leaves admin pages cold for non-admins", () => {
    readInitialBootstrap.mockReturnValue({ current_user: { admin: false } })

    render(<ChunkWarmupStarter />)

    expect(startChunkWarmup).toHaveBeenCalledWith(expect.objectContaining({ skipGroups: ["admin"] }))
  })

  it("reports the page busy while a query or mutation is in flight, so warm-up yields to it", async () => {
    readInitialBootstrap.mockReturnValue({ current_user: { admin: false } })
    const queryClient = new QueryClient()

    render(<ChunkWarmupStarter />, queryClient)

    const { isForegroundBusy } = startChunkWarmup.mock.calls[0][0] as { isForegroundBusy: () => boolean }
    expect(isForegroundBusy()).toBe(false)

    let finishQuery!: (value: string) => void
    const query = queryClient.fetchQuery({ queryKey: ["page-data"], queryFn: () => new Promise<string>((resolve) => (finishQuery = resolve)) })
    expect(isForegroundBusy()).toBe(true)
    finishQuery("done")
    await query
    expect(isForegroundBusy()).toBe(false)

    let finishMutation!: () => void
    const mutation = queryClient
      .getMutationCache()
      .build(queryClient, { mutationFn: () => new Promise<void>((resolve) => (finishMutation = resolve)) })
      .execute(undefined)
    await Promise.resolve()
    expect(isForegroundBusy()).toBe(true)
    finishMutation()
    await mutation
    expect(isForegroundBusy()).toBe(false)
  })

  it("warms nothing for a signed-out visitor", () => {
    readInitialBootstrap.mockReturnValue({ current_user: null })

    render(<ChunkWarmupStarter />)

    expect(startChunkWarmup).not.toHaveBeenCalled()
    expect(disableChunkWarmup).toHaveBeenCalledWith("signed_out")
  })

  it("skips warm-up against the Vite dev server", () => {
    vi.stubEnv("MODE", "development")
    readInitialBootstrap.mockReturnValue({ current_user: { admin: true } })

    render(<ChunkWarmupStarter />)

    expect(startChunkWarmup).not.toHaveBeenCalled()
    expect(disableChunkWarmup).toHaveBeenCalledWith("dev_server")
  })
})
