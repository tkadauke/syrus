import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { AdminInstallations } from "./AdminInstallations"

function installationRepository(overrides: Record<string, unknown> = {}) {
  return {
    id: 1,
    slug: "acme/widgets",
    owner: "acme",
    name: "widgets",
    owner_user: { id: 2, email_address: "ada@example.com", admin: false },
    app_credential_active: true,
    app_credential_inactive_reason: null,
    recommended_next_action: null,
    credential_mode: "app",
    account_login: "acme",
    installation_removed_at: null,
    github_owner_id: 100,
    github_repository_id: 200,
    ...overrides
  }
}

function installationsPayload(overrides: Record<string, unknown> = {}) {
  return {
    github_app_registered: true,
    github_app_slug: "syrus-app",
    latest_sync: { last_attempted_at: null, last_successful_at: null, duration_ms: null, records_seen: null, error_class: null, error_message: null },
    pat_owner_groups: [],
    repositories: [installationRepository()],
    ...overrides
  }
}

function renderRoute(payloadOverrides: Record<string, unknown> = {}) {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(installationsPayload(payloadOverrides)))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/admin/installations"]}>
        <AdminInstallations />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("AdminInstallations repositories configurable columns", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  afterEach(() => {
    vi.useRealTimers()
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("renders the raw-table-converted repositories grid with its default columns", async () => {
    renderRoute()

    expect(await screen.findByRole("columnheader", { name: "Repository" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Syrus owner" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "App" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "PAT" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Account" })).toBeInTheDocument()
    expect(screen.getByText("acme/widgets")).toBeInTheDocument()
  })

  it("hides an optional column and persists it under an installations-specific key", async () => {
    const view = renderRoute()

    await screen.findByRole("columnheader", { name: "Syrus owner" })

    const headers = () => screen.getAllByRole("columnheader").map((header) => header.textContent)
    const hiddenColumn = screen.getByRole("columnheader", { name: "Syrus owner" })
    const remaining = screen
      .getAllByRole("columnheader")
      .filter((header) => header !== hiddenColumn)
      .map((header) => header.textContent)
    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    const menu = await screen.findByRole("menu")
    fireEvent.click(within(menu).getByRole("checkbox", { name: "Syrus owner" }))

    await waitFor(() => {
      expect(screen.queryByRole("columnheader", { name: "Syrus owner" })).not.toBeInTheDocument()
    })
    // Repository stays -- it's the required identity column and never appears in the picker.
    expect(screen.getByRole("columnheader", { name: "Repository" })).toBeInTheDocument()

    const saved: string[] = JSON.parse(window.localStorage.getItem("syrus.admin.installations.repositories.visible_columns") ?? "[]")
    expect(saved).not.toHaveLength(0)
    expect(saved).not.toContain("syrus_owner")
    expect(saved).not.toContain("repository")

    view.unmount()
    renderRoute()
    await waitFor(() => expect(headers()).toEqual(remaining))
  })

  it("shows the empty state when there are no repositories", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(installationsPayload({ repositories: [] })))
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/app-shell/admin/installations"]}>
          <AdminInstallations />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("No repositories configured.")).toBeInTheDocument()
  })

  it("uses count-driven PAT repository copy", async () => {
    renderRoute({
      pat_owner_groups: [
        { owner: "solo", repository_count: 1, install_url: "https://example.com/solo" },
        { owner: "many", repository_count: 2, install_url: "https://example.com/many" }
      ]
    })

    expect(await screen.findByText("1 PAT-only repository")).toBeInTheDocument()
    expect(screen.getByText("2 PAT-only repositories")).toBeInTheDocument()
  })

  it("shows refresh failures instead of silently leaving the page unchanged", async () => {
    vi.spyOn(window, "fetch").mockImplementation((_input, options) =>
      Promise.resolve(
        options?.method === "POST" ? jsonResponse({ error: { message: "Installation sync is unavailable" } }, 503) : jsonResponse(installationsPayload())
      )
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/app-shell/admin/installations"]}>
          <AdminInstallations />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(await screen.findByRole("button", { name: "Refresh installation list" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Installation sync is unavailable")
  })

  it("shows the queued message and polls for completed sync data", async () => {
    let slug = "acme/widgets"
    vi.spyOn(window, "fetch").mockImplementation(async (_input, options) => {
      if (options?.method === "POST") return jsonResponse({ ...installationsPayload(), message: "Installation sync queued." })
      return jsonResponse(installationsPayload({ repositories: [installationRepository({ slug })] }))
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <AdminInstallations />
        </MemoryRouter>
      </QueryClientProvider>
    )
    const refreshButton = await screen.findByRole("button", { name: "Refresh installation list" })
    vi.useFakeTimers({ shouldAdvanceTime: true })
    fireEvent.click(refreshButton)
    expect(await screen.findByText("Installation sync queued.")).toBeInTheDocument()
    await waitFor(() => expect(client.isFetching()).toBe(0))

    slug = "acme/synced"
    await act(async () => {
      await vi.runOnlyPendingTimersAsync()
    })
    expect(await screen.findByText(slug)).toBeInTheDocument()
  })
})
