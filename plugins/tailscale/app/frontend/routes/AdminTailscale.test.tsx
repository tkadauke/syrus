import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import type { AdminTailscaleStatus } from "../api/adminTailscale"
import { AdminTailscale } from "./AdminTailscale"

describe("AdminTailscale", () => {
  // NY59: Syrus no longer adds the tailnet hostname to the allowed hosts at
  // runtime, so the page tells the operator exactly what to add.
  it("shows the tailnet host to add to SYRUS_ALLOWED_HOSTS when it is not allowed yet", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(payload({ allowed_host_configured: false }))))

    renderRoute(<AdminTailscale />)

    expect(await screen.findByText("Add this host to SYRUS_ALLOWED_HOSTS and restart Syrus so requests over the tailnet are accepted:")).toBeInTheDocument()
    expect(screen.getAllByText("my-box.tail12345.ts.net").length).toBeGreaterThan(0)
  })

  it("does not show the hint once the host is allowed", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(payload({ allowed_host_configured: true }))))

    renderRoute(<AdminTailscale />)

    expect(await screen.findByText("Tailnet host allowed")).toBeInTheDocument()
    expect(screen.queryByText(/Add this host to SYRUS_ALLOWED_HOSTS/)).not.toBeInTheDocument()
  })
})

function renderRoute(children: ReactNode) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/app-shell/admin/tailscale"]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

function payload(overrides: Partial<AdminTailscaleStatus> = {}): AdminTailscaleStatus {
  return {
    daemon_running: true,
    connected: true,
    hostname: "my-box.tail12345.ts.net",
    tailscale_url: "https://my-box.tail12345.ts.net",
    auth_key_present: true,
    allowed_host: "my-box.tail12345.ts.net",
    allowed_host_configured: false,
    ...overrides
  }
}
