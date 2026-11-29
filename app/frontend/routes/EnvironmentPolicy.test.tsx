import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import { jsonResponse } from "../testSupport"
import { EnvironmentPolicy } from "./EnvironmentPolicy"

const payload = {
  policy: {
    builder: {
      max_concurrent_builds: 2,
      max_concurrent_per_namespace: 1,
      max_attempts: 3,
      cpus: 2,
      memory_bytes: 4096,
      storage_bytes: 8192,
      timeout_seconds: 1500,
      log_bytes: 1024,
      max_output_bytes: 8192
    },
    verification: { blocked_severities: ["critical", "high"], prohibited_packages: [] },
    base: { supported_abi_min: 1, supported_abi_max: 1, automatic_rollback_threshold: 3 },
    revocation: { severe_running_turns: "terminate" as const },
    cache: { max_bytes: 8192, max_concurrent_pulls: 2, prefetch_active: false },
    scratch: { profile: "standard" as const, size: "1g" }
  },
  registry: { configured: true, url: "https://registry.example", repository_prefix: "syrus" },
  network_rules_path: "/admin/environment_policy/network_rules"
}

function renderPage() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <EnvironmentPolicy />
      </QueryClientProvider>
    </MemoryRouter>
  )
}

describe("EnvironmentPolicy", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows safe registry status and saves the edited policy", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(jsonResponse(init?.method === "PATCH" ? { ...payload, message: "Environment policy updated." } : payload))
      )
    renderPage()

    expect(await screen.findByText("https://registry.example/syrus")).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Concurrent builds"), { target: { value: "4" } })
    fireEvent.click(screen.getByRole("button", { name: "Save policy" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(2))
    expect(await screen.findByText("Environment policy updated.")).toBeInTheDocument()
    expect(String(fetchSpy.mock.calls[1][0])).toBe("/api/v1/app/admin/environment_policy")
    expect(JSON.parse(String(fetchSpy.mock.calls[1][1]?.body)).environment_policy.builder.max_concurrent_builds).toBe(4)
    expect(screen.getByRole("link", { name: "Manage retention settings" })).toHaveAttribute("href", "/admin/retention_settings")
    expect(screen.getByRole("link", { name: "Manage build-network rules" })).toHaveAttribute("href", "/admin/environment_policy/network_rules")
  })
})
