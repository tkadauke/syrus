import { PermissionsSettingsRoute } from "./PermissionsSettings"
import { searchSettings } from "../components/settingsSearch/search"
import { UserDestination, useSettingsDestination } from "../components/settingsSearch/useSettingDestination"
import { setupStatus } from "../test/app/bootstrap"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, renderHook, waitFor } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { ThemeProvider } from "../contexts/ThemeContext"
import { credentialsPayload, notificationPreferencesPayload } from "../test/app/settingsPayloads"
import { jsonResponse } from "../testSupport"
import { AccountProfileRoute, AgentSettingsRoute, CredentialsRoute, PreferencesRoute } from "./AccountSettings"
import { ConnectedPlatformsRoute } from "./ConnectedPlatforms"
import { NotificationsSettingsRoute } from "./NotificationsSettings"
import { ThemesSettingsRoute } from "./ThemesSettings"
import { useUserSettingsPages } from "./userSettingsSearch"

describe("personal setting destinations", () => {
  afterEach(() => {
    vi.restoreAllMocks()
    document.documentElement.classList.remove("dark")
  })

  it("resolves permission fields in their linked views and keeps both search scopes isolated", async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    client.setQueryData(["permission_rules"], { permission_hub_mode: "advanced", rules: [], inherited: [], profiles: [], current_profiles: {} })
    client.setQueryData(["approval_delegations"], {
      enabled: true,
      providers: [{ provider_key: "example", display_name: "Example" }],
      delegations: [],
      history: [],
      human_only: { effects: [], capabilities: [] }
    })
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ history: [], active_leases: [] }))
    const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={client}>{children}</QueryClientProvider>
    const { result } = renderHook(
      () => useUserSettingsPages([{ key: "permissions", label: "Permissions", path: "/settings/permissions", groupId: "account" }], [], false),
      { wrapper }
    )
    const pages = result.current
    const mixed = [...pages, { id: "system", label: "System policies", scope: "admin" as const, to: "/settings/edit" }]
    expect(searchSettings(mixed, "user", "System policies")).toEqual([])
    expect(searchSettings(mixed, "admin", "Permissions")).toEqual([])
    const fields = pages[0].fields ?? []
    expect(fields.some((field) => field.id === "delegation-ai.provider")).toBe(true)
    for (const field of fields) {
      const { container, unmount } = render(
        <MemoryRouter initialEntries={[field.to ?? pages[0].to]}>
          <PermissionsSettingsRoute />
        </MemoryRouter>,
        { wrapper }
      )
      await waitFor(() => expect(container.querySelector(`[data-setting="${field.id}"]`), field.label).toBeVisible())
      unmount()
    }
  })

  it("links to subscription controls without indexing account labels or secrets", async () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    const payload = credentialsPayload()
    client.setQueryData(["setup"], setupStatus())
    client.setQueryData(["credentials"], {
      ...payload,
      provider_accounts: [{ id: "fixture", name: "Private subscription", enabled: false, provider_key: "claude" }]
    })
    client.setQueryData(["credential-options"], { options: { ...payload.options, has_provider_accounts: true } })
    client.setQueryData(["credential-provider-routing-rules"], { provider_routing_rules: [] })
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({}))
    const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={client}>{children}</QueryClientProvider>
    const { result } = renderHook(
      () => useUserSettingsPages([{ key: "credentials", label: "Credentials", path: "/credentials", groupId: "account" }], [], false),
      { wrapper }
    )
    expect(searchSettings(result.current, "user", "Private subscription")).toEqual([])
    const fields = result.current[0].fields ?? []
    expect(fields.some((field) => field.id === "weight")).toBe(true)
    function Destination() {
      const { content, target } = useSettingsDestination(result.current, "/credentials")
      return (
        <div ref={content}>
          <UserDestination.Provider value={target}>
            <CredentialsRoute />
          </UserDestination.Provider>
        </div>
      )
    }
    for (const { id, label } of fields.filter((field) => !field.id.startsWith("routing-"))) {
      const { unmount } = render(
        <MemoryRouter initialEntries={["/credentials#" + id]}>
          <Destination />
        </MemoryRouter>,
        { wrapper }
      )
      await waitFor(() => {
        const row = document.querySelector<HTMLElement>(`[data-setting="${id}"]`)
        expect(row, label).toHaveFocus()
        expect(row, label).toBeVisible()
      })
      unmount()
    }
  })

  it.each([
    ["profile", AccountProfileRoute],
    ["preferences", PreferencesRoute],
    ["agent_settings", AgentSettingsRoute],
    ["notifications", NotificationsSettingsRoute],
    ["connected_platforms", ConnectedPlatformsRoute],
    ["themes", ThemesSettingsRoute],
    ["credentials", CredentialsRoute]
  ] as const)("resolves registered %s fields on the rendered page", async (key, Page) => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    const payload = credentialsPayload()
    client.setQueryData(["credential-options"], {
      options: { ...payload.options, provider_routing_options: { action_strategies: [{ value: "fallback_order" }, { value: "panel" }] } }
    })
    client.setQueryData(["credentials"], payload)
    client.setQueryData(["credential-provider-routing-rules"], { provider_routing_rules: [] })
    client.setQueryData(["setup"], setupStatus({ first_successful_job_completed: false }))
    client.setQueryData(["themes"], {
      themes: [{ id: 2, name: "Private custom theme", slug: "private", built_in: false, position: 0, tokens: { light: {}, dark: {} } }]
    })
    client.setQueryData(["platform_identities"], { platform_identities: [], available_platforms: [{ platform: "slack", configured: true }] })
    client.setQueryData(["notification_preferences"], notificationPreferencesPayload())
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({}))
    const wrapper = ({ children }: { children: ReactNode }) => (
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <ThemeProvider theme={key === "themes" ? "dark" : "light"}>{children}</ThemeProvider>
        </MemoryRouter>
      </QueryClientProvider>
    )
    const { result } = renderHook(() => useUserSettingsPages([{ key, label: key, path: "/", groupId: "account" }], [], false), { wrapper })
    const { container, rerender } = render(<Page />, { wrapper })
    const fields = result.current[0].fields ?? []
    expect(fields.length).toBeGreaterThan(0)
    await waitFor(() => {
      for (const field of fields) {
        expect(field.label).not.toMatch(
          /^(account_settings|notifications|credential_cards|themes|common:|provider_accounts|provider_routing|question_eagerness)\./
        )
        if (field.id.startsWith("routing-")) continue
        expect(container.querySelector(`[data-setting="${field.id}"]`), field.label).toBeVisible()
      }
    })
    for (const { id, label } of fields.filter((field) => field.id.startsWith("routing-"))) {
      rerender(
        <UserDestination.Provider value={{ id, key: id }}>
          <Page key={id} />
        </UserDestination.Provider>
      )
      await waitFor(() => expect(document.querySelector(`[data-user-setting-portal="${id}"] [data-setting="${id}"]`), label).toBeVisible())
    }
    for (const row of container.querySelectorAll<HTMLElement>("[data-setting]")) {
      expect(
        fields.some((field) => field.id === row.dataset.setting),
        row.dataset.setting
      ).toBe(true)
    }
  })
})
