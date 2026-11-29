import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import { RuntimeImageOperations } from "./RuntimeImageOperations"

const payload = {
  checks: [{ name: "scanner currency", status: "warn", detail: "latest image scan is over 24 hours old" }],
  builds: { requests: { queued: 2 }, oldest_queued_seconds: 42, stale_attempts: 0 },
  images: { available: 3 },
  retained: { count: 1, expiring_soon: 0 },
  pulls: { registry_unavailable: 1 },
  pull_hit_ratio: 0.8,
  cache: [{ hostname: "worker-a", entries: 3, bytes: 2_000_000_000 }],
  scanner: { latest_scanned_at: null, scanner_name: null, scanner_version: null, database_version: null, age_seconds: null, running: 0 },
  reconciliation: { failed: 1, orphans: 2, repaired: 4, last_event_at: null },
  incompatible_environments: [{ image_id: 4, digest: "sha256:abc", reasons: ["abi_unsupported"], blocked: true }],
  revocations: { images: 1, events_24h: 1, failed_terminations_24h: 0 },
  cleanup_failures: [],
  recent_audit: [{ id: 1, event_type: "reconcile.orphan_digest", outcome: "detected", digest: null, actor: "system", occurred_at: "2026-01-01T00:00:00Z" }]
}

function renderPage() {
  render(
    <MemoryRouter>
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <RuntimeImageOperations />
      </QueryClientProvider>
    </MemoryRouter>
  )
}

describe("RuntimeImageOperations", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows operational health, accessible tables, audit export, and queues reconciliation", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) => Promise.resolve(init?.method === "POST" ? new Response(null, { status: 202 }) : jsonResponse(payload)))
    renderPage()
    expect(await screen.findByRole("heading", { name: "Environment operations" })).toBeInTheDocument()
    expect(await screen.findByText("worker-a")).toBeInTheDocument()
    expect(screen.getByText("latest image scan is over 24 hours old")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Export audit CSV" })).toHaveAttribute("href", "/api/v1/app/admin/runtime_images/audit.csv")
    fireEvent.click(screen.getByRole("button", { name: "Run reconciliation" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(2))
    expect(String(fetchSpy.mock.calls[1][0])).toBe("/api/v1/app/admin/runtime_images/reconcile")
  })
})
