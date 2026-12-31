import { act, fireEvent, render, screen } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { ApiVersionBanner } from "./ApiVersionBanner"
import { announceAppUpdate, resetAppUpdateForTests } from "../lib/appUpdate"

describe("ApiVersionBanner", () => {
  afterEach(() => {
    resetAppUpdateForTests()
    window.sessionStorage.clear()
    vi.unstubAllGlobals()
  })

  it("shows a dismissible notice for a compatible revision without reloading", async () => {
    render(<ApiVersionBanner />)

    act(() => announceAppUpdate("compatible", "revision:new"))

    expect(screen.getByRole("status")).toHaveTextContent("A new version of Syrus is available.")
    expect(screen.getByRole("button", { name: "Reload" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Dismiss notification" })).toBeInTheDocument()
  })

  it("persists a breaking-update prompt and starts one worker update", async () => {
    const update = vi.fn().mockResolvedValue(undefined)
    const getRegistration = vi.fn().mockResolvedValue({ update })
    vi.stubGlobal("navigator", { ...window.navigator, serviceWorker: { getRegistration } })
    render(<ApiVersionBanner />)
    const { checkApiVersion, EXPECTED_API_VERSION, readApiVersionMismatch } = await import("../api/version")

    const actual = EXPECTED_API_VERSION + 1
    await act(async () => {
      checkApiVersion({ v: actual })
      checkApiVersion({ v: actual })
    })

    expect(screen.getByRole("alert")).toHaveTextContent("Syrus must reload because the API changed")
    expect(screen.getByRole("button", { name: "Reload now" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Dismiss notification" })).not.toBeInTheDocument()
    expect(readApiVersionMismatch()).toEqual({ actual, expected: EXPECTED_API_VERSION })
    expect(update).toHaveBeenCalledTimes(1)
  })

  it("shows a dismissed compatible notice again for the next revision", () => {
    render(<ApiVersionBanner />)

    act(() => announceAppUpdate("compatible", "revision:new"))
    fireEvent.click(screen.getByRole("button", { name: "Dismiss notification" }))
    expect(screen.queryByRole("status")).not.toBeInTheDocument()

    act(() => announceAppUpdate("compatible", "revision:newer"))
    expect(screen.getByRole("status")).toHaveTextContent("A new version of Syrus is available.")
  })
})
