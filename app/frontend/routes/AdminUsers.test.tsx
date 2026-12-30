import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { AdminUserDetailRoute, AdminUsersIndex } from "./AdminUsers"

function userRow(overrides: Record<string, unknown> = {}) {
  return {
    id: 1,
    email_address: "ada@example.com",
    name: "Ada Lovelace",
    first_name: "Ada",
    last_name: "Lovelace",
    profile_bio: null,
    profile_location: null,
    profile_company: null,
    profile_website: null,
    display_name: "Ada Lovelace",
    github_handle: "ada",
    admin: false,
    role: "developer",
    scheduling_paused: false,
    agent_provider: "claude",
    chat_provider: null,
    codex_auth_mode: "api_key",
    has_github_token: true,
    has_claude_token: true,
    has_codex_token: false,
    has_codex_api_key: false,
    has_codex_auth_json: false,
    has_muse_token: false,
    has_api_token: false,
    agent_max_turns: 200,
    github_api_blocked: false,
    github_api_blocked_at: null,
    github_api_blocked_reason: null,
    github_rate_limit: null,
    provider_availability: {
      claude: {
        provider: "claude",
        label: "Claude",
        model: null,
        state: "auth_error",
        open: true,
        usage_exhausted: false,
        retry_after: null,
        reason: "Provider authentication expired.",
        message: "Claude credentials need reauthorization.",
        evidence: {
          current: {
            status: "auth_error",
            source: "usage_probe",
            observed_at: "2026-01-01T00:00:00Z",
            http_status: 401
          }
        }
      }
    },
    needs_attention: true,
    needs_attention_reason: "stale_provider_credential",
    credential_attention: {
      reason: "stale_provider_credential",
      message: "Claude credentials have been failing authentication for blocked work.",
      provider: "claude",
      provider_label: "Claude",
      observed_at: "2026-01-01T00:00:00Z",
      stale_after_seconds: 21600,
      blocked_work_units_count: 2
    },
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
    ...overrides
  }
}

function usersPayload(overrides: Record<string, unknown> = {}) {
  return {
    active_smart_folder_id: null,
    smart_folders: [],
    filter: {},
    controls: { filter_schema: [] },
    filters: {},
    count: 1,
    pagination: {
      page: 1,
      per_page: 100,
      total: 1,
      total_pages: 1,
      has_previous_page: false,
      has_next_page: false,
      previous_page: null,
      next_page: null,
      first_item: 1,
      last_item: 1
    },
    sort: { column: "email", direction: "asc" },
    users: [userRow()],
    ...overrides
  }
}

function renderRoute() {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(usersPayload()))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/admin/users"]}>
        <AdminUsersIndex />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderDetailRoute(fetchImplementation: typeof fetch) {
  vi.spyOn(window, "fetch").mockImplementation(fetchImplementation)
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/admin/users/1"]}>
        <Routes>
          <Route path="/app-shell/admin/users/:id" element={<AdminUserDetailRoute />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function userDetail() {
  return { ...userRow(), sign_in_identities: [], recent_jobs: [], recent_runs: [], recent_admin_actions: [] }
}

describe("AdminUsers configurable columns", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("shows every default column for the raw-table-converted users grid", async () => {
    renderRoute()

    expect(await screen.findByRole("columnheader", { name: "User" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "GitHub" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Admin" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Role" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Agent" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Chat provider" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Auth mode" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Scheduling" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Tokens" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Attention" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "API token" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "GH API" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "GH blocked at" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "GH rate" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Ada Lovelace" })).toBeInTheDocument()
    expect(screen.getAllByRole("cell", { name: "yes" })).not.toHaveLength(0)
    expect(screen.getByText("Showing 1-1 of 1 users")).toBeInTheDocument()
  })

  it("hides an optional column through the column picker and persists it under a users-specific key", async () => {
    const view = renderRoute()

    await screen.findByRole("columnheader", { name: "User" })

    const headers = () => screen.getAllByRole("columnheader").map((header) => header.textContent)
    const hiddenColumn = screen.getByRole("columnheader", { name: "GH rate" })
    const remaining = screen
      .getAllByRole("columnheader")
      .filter((header) => header !== hiddenColumn)
      .map((header) => header.textContent)
    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    const menu = await screen.findByRole("menu")
    fireEvent.click(within(menu).getByRole("checkbox", { name: "GH rate" }))

    await waitFor(() => {
      expect(screen.queryByRole("columnheader", { name: "GH rate" })).not.toBeInTheDocument()
    })
    // User stays -- it's the required identity column and never appears in the picker.
    expect(screen.getByRole("columnheader", { name: "User" })).toBeInTheDocument()

    const saved: string[] = JSON.parse(window.localStorage.getItem("syrus.admin.users.visible_columns") ?? "[]")
    expect(saved).not.toHaveLength(0)
    expect(saved).not.toContain("gh_rate")
    expect(saved).not.toContain("user")

    view.unmount()
    renderRoute()
    await waitFor(() => expect(headers()).toEqual(remaining))
  })

  it("shows role update failures", async () => {
    renderDetailRoute((_input, init) =>
      Promise.resolve(init?.method === "PATCH" ? jsonResponse({ error: { message: "Role update forbidden" } }, 403) : jsonResponse(userDetail()))
    )

    fireEvent.change(await screen.findByRole("combobox", { name: "User role" }), { target: { value: "product_owner" } })

    expect(await screen.findByRole("alert")).toHaveTextContent("Role update forbidden")
  })

  it("shows scheduling update failures", async () => {
    renderDetailRoute((_input, init) =>
      Promise.resolve(init?.method === "POST" ? jsonResponse({ error: { message: "Scheduling update failed" } }, 422) : jsonResponse(userDetail()))
    )

    fireEvent.click(await screen.findByRole("button", { name: "Pause scheduling" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Scheduling update failed")
  })
})
