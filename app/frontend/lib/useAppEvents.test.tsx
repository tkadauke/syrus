import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, renderHook } from "@testing-library/react"
import type { ReactNode } from "react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { useAppEvents } from "./useAppEvents"
import { resetAppConsumerForTest } from "./actionCable"

const { createConsumer, unsubscribe } = vi.hoisted(() => ({
  createConsumer: vi.fn(),
  unsubscribe: vi.fn()
}))

vi.mock("@rails/actioncable", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@rails/actioncable")>()),
  createConsumer
}))

type Connection = { connected(): void; disconnected(): void }

function wrapper({ children }: { children: ReactNode }) {
  const queryClient = new QueryClient()
  return <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
}

describe("useAppEvents", () => {
  let connection: Connection
  const reportLive = vi.fn()

  beforeEach(() => {
    connection = {
      connected: () => {
        throw new Error("AppUserChannel did not subscribe")
      },
      disconnected: () => {
        throw new Error("AppUserChannel did not subscribe")
      }
    }
    unsubscribe.mockClear()
    reportLive.mockClear()
    vi.stubGlobal("Notification", { permission: "granted" })
    vi.stubGlobal("syrusShell", { notifications: { reportLive } })
    createConsumer.mockReturnValue({
      subscriptions: {
        create({ channel }: { channel: string }, callbacks: Connection) {
          if (channel === "AppUserChannel") connection = callbacks
          return { unsubscribe }
        }
      }
    })
  })

  afterEach(() => {
    resetAppConsumerForTest()
    vi.unstubAllGlobals()
    vi.useRealTimers()
  })

  it("reports live notifications to the desktop shell when the channel connects", () => {
    renderHook(() => useAppEvents(), { wrapper })
    act(() => connection.connected())
    expect(reportLive).toHaveBeenLastCalledWith(true)
  })

  it("reports the cable no-longer-subscribed on unmount, alongside unsubscribing", () => {
    const { unmount } = renderHook(() => useAppEvents(), { wrapper })
    act(() => connection.connected())
    reportLive.mockClear()

    unmount()

    expect(unsubscribe).toHaveBeenCalledOnce()
    expect(reportLive).toHaveBeenLastCalledWith(false)
  })

  it("keeps transient disconnects ambient during the grace window", () => {
    vi.useFakeTimers()
    const { result } = renderHook(() => useAppEvents(), { wrapper })
    act(() => connection.connected())

    act(() => connection.disconnected())

    expect(result.current.isDisconnected).toBe(true)
    expect(result.current.status).toBe("connected")
    expect(result.current.events[0].kind).toBe("disconnected")

    act(() => {
      vi.advanceTimersByTime(3999)
      connection.connected()
    })

    expect(result.current.status).toBe("connected")
    expect(result.current.justReconnected).toBe(false)
    expect(result.current.events[0].kind).toBe("connected")
  })

  it("surfaces reconnecting after the grace window and only then reports reconnected", () => {
    vi.useFakeTimers()
    const { result } = renderHook(() => useAppEvents(), { wrapper })
    act(() => connection.connected())

    act(() => connection.disconnected())
    act(() => vi.advanceTimersByTime(4000))

    expect(result.current.status).toBe("reconnecting")
    expect(result.current.events[0].kind).toBe("reconnecting")

    act(() => connection.connected())

    expect(result.current.status).toBe("connected")
    expect(result.current.justReconnected).toBe(true)
    expect(result.current.events[0].kind).toBe("reconnected")
  })
})
