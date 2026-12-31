import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { lazy, Suspense, useState } from "react"
import { vi } from "vitest"
import { afterEach, beforeEach, describe, expect, it } from "vitest"

import { jsonResponse } from "../testSupport"
import { PluginErrorBoundary, PluginRenderBoundary } from "./PluginErrorBoundary"

const Throw = () => {
  throw new Error("broken plugin")
}

describe("PluginErrorBoundary", () => {
  beforeEach(() => {
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ id: 1 }))
  })
  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it("isolates render errors and reports the plugin name", async () => {
    render(
      <PluginErrorBoundary pluginName="weather">
        <Throw />
      </PluginErrorBoundary>
    )
    expect(screen.getByRole("alert")).toHaveTextContent("weather")
    await waitFor(() => {
      const request = vi.mocked(window.fetch).mock.calls.find(([url, init]) => url === "/api/v1/app/browser_errors" && init?.method === "POST")
      expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ browser_error: { metadata: { boundary: "plugin:weather" } } })
    })
  })

  // Regression: a suspending plugin component had no Suspense boundary of its
  // own, so React threw #426 into this error boundary and the plugin showed
  // "could not be displayed" instead of rendering once it loaded.
  it("shows a loading state for a suspending plugin component instead of failing", async () => {
    let resolveChunk: (module: { default: () => JSX.Element }) => void = () => {}
    const Loaded = lazy(
      () =>
        new Promise<{ default: () => JSX.Element }>((resolve) => {
          resolveChunk = resolve
        })
    )
    render(
      <PluginErrorBoundary pluginName="rails">
        <Loaded />
      </PluginErrorBoundary>
    )

    expect(screen.getByTestId("plugin-loading")).toHaveTextContent("Loading...")
    resolveChunk({ default: () => <p>Schema ERD</p> })

    expect(await screen.findByText("Schema ERD")).toBeInTheDocument()
    expect(screen.queryByRole("alert")).not.toBeInTheDocument()
  })

  it("isolates lazy-load rejections", async () => {
    const Rejected = lazy(() => Promise.reject(new Error("chunk missing")))
    render(
      <PluginErrorBoundary pluginName="weather">
        <Suspense fallback="loading">
          <Rejected />
        </Suspense>
      </PluginErrorBoundary>
    )
    expect(await screen.findByRole("alert")).toHaveTextContent("weather")
  })

  it("offers recovery by reloading the application", () => {
    const reload = vi.fn()
    vi.stubGlobal("location", { ...window.location, reload })
    render(
      <PluginErrorBoundary pluginName="weather">
        <Throw />
      </PluginErrorBoundary>
    )
    fireEvent.click(screen.getByRole("button"))
    expect(reload).toHaveBeenCalled()
  })

  it("preserves rendered plugin state across parent rerenders", () => {
    function StatefulPlugin() {
      const [count, setCount] = useState(0)
      return <button onClick={() => setCount((value) => value + 1)}>Count: {count}</button>
    }

    const view = render(<PluginRenderBoundary pluginName="weather" render={() => <StatefulPlugin />} />)
    fireEvent.click(screen.getByRole("button", { name: "Count: 0" }))
    view.rerender(<PluginRenderBoundary pluginName="weather" render={() => <StatefulPlugin />} />)

    expect(screen.getByRole("button", { name: "Count: 1" })).toBeInTheDocument()
  })
})
