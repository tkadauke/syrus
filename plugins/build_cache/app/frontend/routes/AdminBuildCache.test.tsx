import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"
import { AdminBuildCache } from "./AdminBuildCache"
import * as useConfirmModule from "@app/hooks/useConfirm"

function buildCachePayload(overrides: Record<string, unknown> = {}) {
  return {
    configured: true,
    stats: {
      object_count: 42,
      total_size_bytes: 123456,
      oldest_object: { key: "a", size: 10, last_modified: "2026-01-01T00:00:00Z" },
      newest_object: { key: "b", size: 20, last_modified: "2026-02-01T00:00:00Z" },
      truncated: false
    },
    stats_error: null,
    pending_request: null,
    recent_requests: [],
    ...overrides
  }
}

function pendingRequestPayload(overrides: Record<string, unknown> = {}) {
  return {
    id: 7,
    scope: "full",
    older_than_days: null,
    reason: "clearing out stale artifacts",
    state: "pending",
    result: null,
    requested_by: "admin@example.com",
    created_at: "2026-08-01T00:00:00Z",
    confirmed_at: null,
    cancelled_at: null,
    ...overrides
  }
}

function renderPage(fetchImpl: (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>, entry = "/admin/build_cache") {
  vi.spyOn(window, "fetch").mockImplementation(fetchImpl as any)
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[entry]}>
        <AdminBuildCache />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("AdminBuildCache", () => {
  afterEach(() => vi.restoreAllMocks())

  it("previews the prepared repository setting without saving until approved", async () => {
    renderPage(
      async () => jsonResponse({ repository: "org/project", basedirs_safe: false }),
      "/admin/build_cache?operation=settings&target=42&account=1&revision=v1&normalize=true"
    )
    expect(await screen.findByRole("checkbox", { name: /Normalize workspace paths/ })).toBeChecked()
    expect(screen.getByRole("button", { name: "Save" })).toBeEnabled()
  })

  it("saves a scoped repository opt-in", async () => {
    const writes: unknown[] = []
    renderPage(async (input, init) => {
      expect(String(input)).toContain("/repositories/42/build_cache_settings?account=1&revision=v1")
      if (init?.method === "PATCH") writes.push(JSON.parse(String(init.body)))
      return jsonResponse({ repository: "org/project", basedirs_safe: false })
    }, "/admin/build_cache?operation=settings&target=42&account=1&revision=v1")
    const checkbox = await screen.findByRole("checkbox", { name: /Normalize workspace paths/ })
    expect(screen.getByText(/org\/project/)).toBeVisible()
    fireEvent.click(checkbox)
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    expect(await screen.findByText("Cache settings saved.")).toBeVisible()
    expect(writes).toEqual([{ basedirs_safe: true }])
  })

  it("hides a replacement request during a protected handoff", async () => {
    renderPage(
      async () => jsonResponse(buildCachePayload({ pending_request: pendingRequestPayload({ id: 8, updated_at: "v2" }) })),
      "/admin/build_cache?operation=confirm&target=7&account=1&revision=v1"
    )
    expect(await screen.findByText(/target has changed/)).toBeVisible()
    expect(screen.queryByTestId("build-cache-pending-request")).toBeNull()
  })

  it("keeps host-local Xcode clearing available when SCCACHE_BUCKET is unset", async () => {
    renderPage(() => Promise.resolve(jsonResponse(buildCachePayload({ configured: false, stats: null }))))

    expect(await screen.findByText(/not configured/i)).toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Bucket footprint" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Request clear/i })).toBeInTheDocument()
    expect(screen.getByRole("radio", { name: /host-local Xcode caches/i })).toBeChecked()
    expect(screen.queryByRole("radio", { name: /Clear everything/i })).not.toBeInTheDocument()
  })

  it("shows bucket stats when configured", async () => {
    renderPage(() => Promise.resolve(jsonResponse(buildCachePayload())))

    expect(await screen.findByRole("heading", { name: "Bucket footprint" })).toBeInTheDocument()
    expect(screen.queryByText(/not configured/i)).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Request clear/i })).toBeInTheDocument()
    expect(screen.getByText("42")).toBeInTheDocument()
  })

  describe("requesting a clear", () => {
    it("does not clear the bucket just from filling out the form", async () => {
      const fetchSpy = vi.fn(() => Promise.resolve(jsonResponse(buildCachePayload())))
      renderPage(fetchSpy)

      await screen.findByRole("button", { name: /Request clear/i })
      fireEvent.change(screen.getByLabelText(/Reason/i), { target: { value: "cleanup" } })

      expect(fetchSpy).not.toHaveBeenCalledWith(expect.stringContaining("/clear_requests"), expect.anything())
    })

    it("disables the request button until a reason is entered", async () => {
      renderPage(() => Promise.resolve(jsonResponse(buildCachePayload())))

      await screen.findByRole("button", { name: /Request clear/i })
      expect(screen.getByRole("button", { name: /Request clear/i })).toBeDisabled()

      fireEvent.change(screen.getByLabelText(/Reason/i), { target: { value: "cleanup" } })

      expect(screen.getByRole("button", { name: /Request clear/i })).toBeEnabled()
    })

    it("creates a pending request (without executing a clear) when submitted", async () => {
      const fetchSpy = vi.fn().mockImplementation((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === "/api/v1/app/admin/build_cache/clear_requests" && init?.method === "POST") {
          return Promise.resolve(jsonResponse(buildCachePayload({ pending_request: pendingRequestPayload() })))
        }
        return Promise.resolve(jsonResponse(buildCachePayload()))
      })
      renderPage(fetchSpy)

      await screen.findByRole("button", { name: /Request clear/i })
      fireEvent.change(screen.getByLabelText(/Reason/i), { target: { value: "clearing out stale artifacts" } })
      fireEvent.click(screen.getByRole("button", { name: /Request clear/i }))

      await waitFor(() => {
        expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/admin/build_cache/clear_requests", expect.objectContaining({ method: "POST" }))
      })
      expect(await screen.findByRole("heading", { name: "Pending clear request" })).toBeInTheDocument()
      // Creating the request must never itself hit a confirm/execute endpoint.
      expect(fetchSpy).not.toHaveBeenCalledWith(expect.stringContaining("/confirm"), expect.anything())
    })
  })

  describe("confirming a pending request", () => {
    async function openConfirmation() {
      fireEvent.click(await screen.findByRole("button", { name: /Confirm and clear/i }))
      return screen.findByRole("dialog", { name: /permanently delete every object/i })
    }

    it("marks the confirmation as destructive", async () => {
      // The dialog exposes destructive intent only through its visual variant.
      const mockConfirm = vi.fn().mockResolvedValue(false)
      vi.spyOn(useConfirmModule, "useConfirm").mockReturnValue({ confirm: mockConfirm, dialog: <></> })
      renderPage(() => Promise.resolve(jsonResponse(buildCachePayload({ pending_request: pendingRequestPayload() }))))

      const confirmButton = await screen.findByRole("button", { name: /Confirm and clear/i })
      fireEvent.click(confirmButton)

      await waitFor(() => {
        expect(mockConfirm).toHaveBeenCalledWith(expect.objectContaining({ destructive: true }))
      })
    })

    it("only calls the confirm endpoint once the user confirms", async () => {
      const fetchSpy = vi.fn().mockImplementation((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === "/api/v1/app/admin/build_cache/clear_requests/7/confirm" && init?.method === "POST") {
          return Promise.resolve(
            jsonResponse(
              buildCachePayload({
                recent_requests: [
                  pendingRequestPayload({
                    state: "confirmed",
                    result: { deleted_count: 3, bytes_freed: 300, truncated: false, delete_error_count: 2 },
                    result_status: "errors"
                  })
                ]
              })
            )
          )
        }
        return Promise.resolve(jsonResponse(buildCachePayload({ pending_request: pendingRequestPayload() })))
      })
      renderPage(fetchSpy)

      const dialog = await openConfirmation()
      expect(fetchSpy).not.toHaveBeenCalledWith(expect.stringContaining("/confirm"), expect.anything())
      fireEvent.click(within(dialog).getByRole("button", { name: /Confirm and clear/i }))

      await waitFor(() => {
        expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/admin/build_cache/clear_requests/7/confirm", expect.objectContaining({ method: "POST" }))
      })
      expect(await screen.findByText(/Cleared/i)).toBeInTheDocument()
      expect(screen.getByText(/2 delete errors/i)).toBeInTheDocument()
    })

    it("does not overwrite the separate stats query with the clear response", async () => {
      let cleared = false
      const fetchSpy = vi.fn().mockImplementation((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === "/api/v1/app/admin/build_cache/stats") {
          return Promise.resolve(
            jsonResponse({
              configured: true,
              stats: {
                object_count: cleared ? 5 : 42,
                total_size_bytes: 123456,
                oldest_object: { key: "a", size: 10, last_modified: "2026-01-01T00:00:00Z" },
                newest_object: { key: "b", size: 20, last_modified: "2026-02-01T00:00:00Z" },
                truncated: false
              },
              stats_error: null
            })
          )
        }
        if (url === "/api/v1/app/admin/build_cache/clear_requests/7/confirm" && init?.method === "POST") {
          cleared = true
          return Promise.resolve(
            jsonResponse(
              buildCachePayload({
                stats: null,
                recent_requests: [
                  pendingRequestPayload({ state: "confirmed", result: { deleted_count: 3, bytes_freed: 300, truncated: false, delete_error_count: 0 } })
                ]
              })
            )
          )
        }
        return Promise.resolve(jsonResponse(buildCachePayload({ stats: null, pending_request: pendingRequestPayload() })))
      })
      renderPage(fetchSpy)

      expect(await screen.findByText("42")).toBeInTheDocument()
      const dialog = await openConfirmation()
      fireEvent.click(within(dialog).getByRole("button", { name: /Confirm and clear/i }))

      expect(await screen.findByText("5")).toBeInTheDocument()
      expect(screen.queryByText(/Stats unavailable/i)).not.toBeInTheDocument()
    })

    it("does not call the confirm endpoint when the user cancels the confirmation dialog", async () => {
      const fetchSpy = vi.fn(() => Promise.resolve(jsonResponse(buildCachePayload({ pending_request: pendingRequestPayload() }))))
      renderPage(fetchSpy)

      const dialog = await openConfirmation()
      fireEvent.click(within(dialog).getByRole("button", { name: /cancel/i }))
      await waitFor(() => expect(dialog).not.toBeInTheDocument())
      expect(screen.getByRole("heading", { name: "Pending clear request" })).toBeVisible()
      expect(fetchSpy).not.toHaveBeenCalledWith(expect.stringContaining("/confirm"), expect.anything())
    })
  })
})
