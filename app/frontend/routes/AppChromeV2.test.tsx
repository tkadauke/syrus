import { EnvironmentNetworkRules } from "./EnvironmentNetworkRules"
import type { AdminSearchMetadata } from "../api/adminPluginPages"
import { searchSettings } from "../components/settingsSearch/search"
import { latestJsonRequest } from "../../../spec/support/jsonRequest"
import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider, useQuery } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { useRef, type ReactElement } from "react"
import { MemoryRouter, Route, Routes, useLocation } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { BootstrapPayload } from "../api/bootstrap"
import type * as chatsApi from "../api/chats"
import type { ChatGroupRecord, ChatNavRecord, ChatsIndexPayload, MoreChatsPayload } from "../api/chats"
import type { MaintenanceTask } from "../api/maintenanceTasks"
import { recentChatsQueryKey } from "../lib/chatCache"
import { AppChromeV2, OPEN_CHAT_DRAWER_EVENT } from "./AppChromeV2"
import {
  SIDEBAR_COLLAPSED_KEY,
  SIDEBAR_WIDTH_KEY,
  adminNavLinkClass,
  adminSubnavLinkClass,
  chatSectionsFromPayload,
  recentChatLinkClass,
  sidebarLinkClass
} from "./appChromeV2/helpers"
import { buildAdminNavItems, adminSearchPages, ADMIN_NAV_GROUPS, CORE_ADMIN_NAV_ITEMS } from "./appChromeV2/adminNav"
import { useMobileChatHeaderControls } from "./chat/MobileChatHeaderContext"
import { useShortcut } from "../contexts/ShortcutsContext"

const searchMetadata: AdminSearchMetadata = {
  tables: [
    { key: "notification", table_name: "notifications", archivable: false },
    { key: "log", table_name: "job_logs", archivable: true }
  ],
  users: [4],
  teams: [{ id: 2, members: [3, 8] }],
  registries: [7],
  features: [{ slug: "sample", name: "Sample flag", experimental: false }],
  plugins: [{ name: "example", label: "Example", toggle: true, experimental: false, fields: [{ key: "limit", label: "Worker limit" }] }],
  policy: ["cpus"],
  severities: ["critical"],
  sources: [
    { key: "source_host", path_scoped: false, ecosystem_configurable: false, requirable: false },
    { key: "internal_mirror", path_scoped: false, ecosystem_configurable: true, requirable: true }
  ],
  rules: [[42, "internal_mirror"]]
}

const html2canvasMock = vi.hoisted(() =>
  vi.fn(async () => ({
    toBlob(callback: (blob: Blob | null) => void) {
      callback(new Blob(["screenshot"], { type: "image/png" }))
    }
  }))
)

vi.mock("html2canvas-pro", () => ({
  default: html2canvasMock
}))

const PLUGIN_ALERT = {
  id: "plugin_fleet_divergence",
  dismissal_key: "plugin_fleet_divergence:3",
  severity: "alarm",
  title: "Plugin fleet has not converged.",
  message: "Diverged.",
  action_steps: ["Review."],
  cta: null,
  actions: []
}

function mobileDrawer() {
  const desktop = screen.queryByTestId("desktop-sidebar")
  const drawer = screen.getAllByTestId("sidebar-content").find((content) => !desktop?.contains(content))
  if (!drawer) throw new Error("Expected the mobile sidebar to open")
  return drawer
}

describe("AppChromeV2", () => {
  beforeEach(() => {
    window.localStorage.clear()
    delete window.syrusShell
    delete window.webkit
    vi.restoreAllMocks()
  })

  it("shows App settings only for the iOS bridge and invokes it without navigating", () => {
    const postMessage = vi.fn()
    window.webkit = { messageHandlers: { syrusAppSettings: { postMessage } } }
    renderAppChrome(<LocationProbe />, { initialEntries: ["/dashboard"], routeWrapper: true })

    const accountNav = screen.getByRole("navigation", { name: "Account" })
    fireEvent.click(within(accountNav).getByRole("button", { name: "Operator" }))
    fireEvent.click(within(accountNav).getByRole("button", { name: "App settings" }))

    expect(postMessage).toHaveBeenCalledWith(null)
    expect(screen.getByTestId("location")).toHaveTextContent("/dashboard")
  })

  it("does not show App settings in browsers or the desktop shell", () => {
    vi.spyOn(navigator, "userAgent", "get").mockReturnValue("Mozilla/5.0 Electron/39.8.10 SyrusDesktop/0.1.5")
    renderAppChrome()

    const accountNav = screen.getByRole("navigation", { name: "Account" })
    fireEvent.click(within(accountNav).getByRole("button", { name: "Operator" }))

    expect(within(accountNav).queryByRole("button", { name: "App settings" })).toBeNull()
  })

  it("keeps stable-channel desktop and mobile brand lockups free of test branding", () => {
    vi.spyOn(navigator, "userAgent", "get").mockReturnValue("Mozilla/5.0 Electron/39.8.10 SyrusDesktop/0.1.5 SyrusDesktopBuild/0.1.5")
    renderAppChrome()

    expect(within(screen.getByTestId("sidebar-content")).getByText("Syrus")).toBeInTheDocument()
    expect(within(screen.getByTestId("mobile-app-header")).getByText("Syrus")).toBeInTheDocument()
    expect(screen.queryByTestId("test-channel-dot")).toBeNull()
    expect(screen.queryByText("Test")).toBeNull()
  })

  it("uses one out-of-flow test-channel marker per expanded desktop and mobile brand lockup", () => {
    vi.spyOn(navigator, "userAgent", "get").mockReturnValue(
      "Mozilla/5.0 Electron/39.8.10 SyrusDesktop/0.1.5-test.3 SyrusDesktopBuild/0.1.5-test.3 SyrusDesktopChannel/test"
    )
    renderAppChrome()

    for (const chrome of [screen.getByTestId("sidebar-content"), screen.getByTestId("mobile-app-header")]) {
      expect(within(chrome).getByText("Syrus")).toBeInTheDocument()
      expect(within(chrome).queryByText("Syrus Test")).toBeNull()
      expect(within(chrome).queryByText("Test")).toBeNull()
      expect(within(chrome).getAllByLabelText(/test build, isolated from your production Syrus/i)).toHaveLength(1)
    }
  })

  it("keeps only the drawer marker when the mobile sidebar is open", () => {
    vi.spyOn(navigator, "userAgent", "get").mockReturnValue("Mozilla/5.0 Electron/39.8.10 SyrusDesktop/0.1.5-test.3 SyrusDesktopChannel/test")
    renderAppChrome()

    const mobileHeader = screen.getByTestId("mobile-app-header")
    fireEvent.click(within(mobileHeader).getByRole("button", { name: "Open sidebar" }))

    expect(within(mobileHeader).queryByLabelText(/test build, isolated from your production Syrus/i)).toBeNull()
    const openDrawer = mobileDrawer()
    expect(within(openDrawer).getByRole("button", { name: "Close sidebar" })).toBeInTheDocument()
    expect(within(openDrawer).getAllByLabelText(/test build, isolated from your production Syrus/i)).toHaveLength(1)
  })

  it("opens the existing mobile chat drawer for the iOS shell event", () => {
    renderAppChrome()

    act(() => window.dispatchEvent(new CustomEvent(OPEN_CHAT_DRAWER_EVENT)))

    const openDrawer = mobileDrawer()
    expect(within(openDrawer).getByRole("button", { name: "Close sidebar" })).toBeInTheDocument()
  })

  it("uses semantic brand tokens for active primary sidebar links", () => {
    const className = sidebarLinkClass(true)

    expect(className).toContain("text-brand")
    expect(className).toContain("bg-brand/10")
    expect(className).not.toMatch(/\b(?:text|bg|border)-blue-/)
  })

  it("uses semantic brand tokens for app chrome active link helpers", () => {
    for (const className of [recentChatLinkClass(true), adminSubnavLinkClass(true), adminNavLinkClass(true)]) {
      expect(className).toContain("text-brand")
      expect(className).toContain("bg-brand/10")
      expect(className).not.toMatch(/\b(?:text|bg|border)-blue-/)
    }
  })

  it("renders the desktop sidebar without data-html2canvas-ignore on desktop viewports so bug report screenshots include it", () => {
    const restoreMatchMedia = mockMatchMedia(false)

    try {
      renderAppChrome()

      const desktopSidebar = screen.getByTestId("desktop-sidebar")
      expect(desktopSidebar).not.toBeNull()
      expect(desktopSidebar).not.toHaveAttribute("data-html2canvas-ignore")
    } finally {
      restoreMatchMedia()
    }
  })

  it("signs out through the app API instead of submitting the legacy HTML form", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="csrf-token">'
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ redirect_to: "/session/new" }))

    renderAppChrome(<LocationProbe />, { initialEntries: ["/app-shell/settings"], routeWrapper: true })

    const accountNav = screen.getByRole("navigation", { name: "Account" })
    fireEvent.click(within(accountNav).getByRole("button", { name: "Operator" }))

    const signOutButton = within(accountNav).getByRole("button", { name: "Sign out" })
    expect(signOutButton.closest("form")).toBeNull()
    fireEvent.click(signOutButton)

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/auth/session",
        expect.objectContaining({
          method: "DELETE",
          credentials: "same-origin",
          headers: expect.objectContaining({
            Accept: "application/json",
            "X-CSRF-Token": "csrf-token"
          })
        })
      )
    })
    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/session/new")
    })
    expect(screen.queryByRole("navigation", { name: "Account" })).toBeNull()
    expect(screen.queryByRole("button", { name: "Operator" })).toBeNull()
  })

  it("renders the desktop sidebar with data-html2canvas-ignore on mobile viewports to exclude it from bug report screenshots", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome()

      const desktopSidebar = screen.getByTestId("desktop-sidebar")
      expect(desktopSidebar).not.toBeNull()
      expect(desktopSidebar).toHaveAttribute("data-html2canvas-ignore")
    } finally {
      restoreMatchMedia()
    }
  })

  it("hides the Publilius Syrus quote on the DB Browser route", () => {
    renderAppChrome(<div>DB Browser</div>, { initialEntries: ["/db_browser"] })

    expect(screen.queryByRole("contentinfo")).not.toBeInTheDocument()
  })

  it("renders desktop shell notices in the sidebar above the account row", async () => {
    window.syrusShell = {
      getState: vi.fn().mockResolvedValue({
        updateReadyVersion: "0.1.3",
        claudeDetected: false,
        skillInstalled: false,
        skillOfferDismissed: false
      }),
      onStateChanged: vi.fn().mockReturnValue(() => {}),
      relaunchToUpdate: vi.fn(),
      installSkill: vi.fn().mockResolvedValue({ ok: true, message: "" }),
      dismissSkillOffer: vi.fn()
    }

    renderAppChrome()

    await screen.findByText("Relaunch to update")
    const notices = screen.getByTestId("shell-notices")
    const accountRow = screen.getByRole("navigation", { name: "Account" })
    // The notice stack sits directly above the username/account row.
    expect(notices.compareDocumentPosition(accountRow) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("uses the display name for the expanded and collapsed account control", () => {
    renderAppChrome()

    const accountNav = screen.getByRole("navigation", { name: "Account" })
    expect(within(accountNav).getByRole("button", { name: "Operator" })).toBeInTheDocument()
    expect(within(accountNav).queryByText("operator@example.com")).toBeNull()

    fireEvent.click(screen.getByRole("separator", { name: "Resize sidebar" }))

    expect(within(accountNav).getByRole("button", { name: "Operator" })).toBeInTheDocument()
    expect(within(accountNav).queryByRole("button", { name: "operator@example.com" })).toBeNull()
  })

  it("does not expose sidebar customization from the collapsed account popup", () => {
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")
    renderAppChrome()

    const accountNav = screen.getByRole("navigation", { name: "Account" })
    fireEvent.click(within(accountNav).getByRole("button", { name: "Operator" }))

    expect(within(accountNav).queryByRole("button", { name: "Customize sidebar" })).toBeNull()
  })

  it("shows exactly one profile link in the settings popup even when showTeamProfile is true", () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const { unmount } = render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={["/repositories"]}>
          <AppChromeV2 initialBootstrap={bootstrapPayload({ team_user_count: 3 })}>
            <div />
          </AppChromeV2>
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))

    const profileLinks = screen.getAllByRole("link", { name: /^Profile$/i })
    expect(profileLinks).toHaveLength(1)
    expect(profileLinks[0]).toHaveAttribute("href", "/profiles/1")
    expect(screen.queryByRole("link", { name: /^My Profile$/i })).toBeNull()
    expect(screen.getByRole("link", { name: "About this Syrus" })).toHaveAttribute("href", "/instance")

    unmount()
  })

  it("highlights the persisted theme in the settings popup picker", () => {
    renderAppChrome(undefined, { bootstrap: bootstrapPayload({ current_user: { ...bootstrapPayload().current_user!, theme: "dark" } }) })

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))

    expect(screen.getByRole("button", { name: "Dark" })).toHaveAttribute("aria-pressed", "true")
    expect(screen.getByRole("button", { name: "Light" })).toHaveAttribute("aria-pressed", "false")
    expect(screen.getByRole("button", { name: "System" })).toHaveAttribute("aria-pressed", "false")
  })

  it("switches theme from the settings popup picker and applies the dark class", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/theme") return Promise.resolve(jsonResponse({ theme: "dark" }))
      if (path === "/api/v1/app/chats") return Promise.resolve(jsonResponse({ chats: [] }))

      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome()

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))
    fireEvent.click(screen.getByRole("button", { name: "Dark" }))

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/theme").body).toMatchObject({ theme: "dark" })
    })
    expect(document.documentElement.classList.contains("dark")).toBe(true)
  })

  it("resolves the system theme option against the OS color-scheme preference", async () => {
    const restoreMatchMedia = mockColorSchemeMatchMedia(true)
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/theme") return Promise.resolve(jsonResponse({ theme: "system" }))
      if (path === "/api/v1/app/chats") return Promise.resolve(jsonResponse({ chats: [] }))

      return Promise.resolve(jsonResponse({}))
    })

    try {
      renderAppChrome()

      fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))
      fireEvent.click(screen.getByRole("button", { name: "System" }))

      await waitFor(() => {
        expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/theme").body).toMatchObject({ theme: "system" })
      })
      expect(document.documentElement.classList.contains("dark")).toBe(true)
    } finally {
      restoreMatchMedia()
    }
  })

  it("collapses the color theme picker by default, showing only the current selection", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/themes") return Promise.resolve(jsonResponse({ themes: [oceanColorTheme(), forestColorTheme()] }))

      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(undefined, {
      bootstrap: bootstrapPayload({
        current_user: { ...bootstrapPayload().current_user!, color_theme: oceanColorTheme(), color_theme_id: oceanColorTheme().id }
      })
    })

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))

    const trigger = await screen.findByRole("button", { name: "Color theme: Ocean" })
    expect(trigger).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByRole("button", { name: "Ocean" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Forest" })).not.toBeInTheDocument()
  })

  it("renders the color theme trigger when the current theme has no tokens payload", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({})))
    const { tokens: _tokens, ...tokenlessTheme } = oceanColorTheme()

    renderAppChrome(undefined, {
      bootstrap: bootstrapPayload({
        current_user: { ...bootstrapPayload().current_user!, color_theme: tokenlessTheme as never, color_theme_id: tokenlessTheme.id }
      })
    })

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))
    expect(await screen.findByRole("button", { name: "Color theme: Ocean" })).toBeInTheDocument()
  })

  it("lists built-in and custom color themes as swatches and highlights the selected one when expanded", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/themes") return Promise.resolve(jsonResponse({ themes: [oceanColorTheme(), forestColorTheme()] }))

      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(undefined, {
      bootstrap: bootstrapPayload({
        current_user: { ...bootstrapPayload().current_user!, color_theme: oceanColorTheme(), color_theme_id: oceanColorTheme().id }
      })
    })

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))
    fireEvent.click(await screen.findByRole("button", { name: "Color theme: Ocean" }))

    await screen.findByRole("button", { name: "Ocean" })
    expect(screen.getByRole("button", { name: "Ocean" })).toHaveAttribute("aria-pressed", "true")
    expect(screen.getByRole("button", { name: "Forest" })).toHaveAttribute("aria-pressed", "false")
  })

  it("switches color theme from the settings popup picker and applies the data-theme attribute", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/themes") return Promise.resolve(jsonResponse({ themes: [oceanColorTheme(), forestColorTheme()] }))
      if (path === `/api/v1/app/themes/${forestColorTheme().id}`) return Promise.resolve(jsonResponse({ theme: forestColorTheme() }))
      if (path === "/api/v1/app/theme")
        return Promise.resolve(jsonResponse({ theme: "light", color_theme_id: forestColorTheme().id, color_theme: forestColorTheme() }))

      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(undefined, {
      bootstrap: bootstrapPayload({
        current_user: { ...bootstrapPayload().current_user!, color_theme: oceanColorTheme(), color_theme_id: oceanColorTheme().id }
      })
    })

    fireEvent.click(screen.getByRole("button", { name: /^Operator$/i }))
    fireEvent.click(await screen.findByRole("button", { name: "Color theme: Ocean" }))
    await screen.findByRole("button", { name: "Forest" })
    fireEvent.click(screen.getByRole("button", { name: "Forest" }))

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/theme").body).toMatchObject({ color_theme_id: forestColorTheme().id })
    })
    expect(document.documentElement.getAttribute("data-theme")).toBe("forest")
  })

  describe("system alert recovery polling", () => {
    afterEach(() => {
      vi.useRealTimers()
    })

    function mockBootstrap(responses: BootstrapPayload[]) {
      let calls = 0
      return {
        count: () => calls,
        spy: vi.spyOn(window, "fetch").mockImplementation((input) => {
          const path = String(input)
          if (path === "/api/v1/app/bootstrap") {
            const next = responses[Math.min(calls, responses.length - 1)]
            calls += 1
            return Promise.resolve(jsonResponse(next))
          }
          if (path === "/api/v1/app/chats") return Promise.resolve(jsonResponse(chatsIndexPayload()))
          return Promise.resolve(jsonResponse({}))
        })
      }
    }

    const github = {
      ...PLUGIN_ALERT,
      id: "github",
      dismissal_key: "github:offline",
      severity: "warn",
      title: "GitHub is unavailable.",
      message: `GitHub could not reach <code>https://github.com/example/${"repository".repeat(10)}</code>.`,
      action_steps: ["Check the <a href='/settings/github'>GitHub connection</a>."],
      cta: { text: "Open settings", path: "/settings" }
    }
    const info = { ...github, id: "github:sync", dismissal_key: "sync:pending", severity: "info", message: "Sync pending." }

    it("pages through one system alert at a time in server order and wraps both ways", () => {
      mockBootstrap([bootstrapPayload({ system_alerts: [PLUGIN_ALERT, github, info] })])
      renderAppChrome(<h1>Incidents</h1>, {
        initialEntries: ["/incidents"],
        bootstrap: bootstrapPayload({ system_alerts: [PLUGIN_ALERT, github, info] })
      })
      const alerts = within(screen.getByRole("region", { name: "System alerts" }))
      const next = alerts.getByRole("button", { name: "Next system alert" })
      const previous = alerts.getByRole("button", { name: "Previous system alert" })
      expect(alerts.getByRole("article")).toHaveTextContent(PLUGIN_ALERT.title)
      expect(alerts.getByRole("status")).toHaveTextContent("1 of 3")
      fireEvent.click(previous)
      expect(alerts.getByRole("article")).toHaveTextContent(info.message)
      expect(alerts.getByRole("status")).toHaveTextContent("3 of 3")
      fireEvent.click(next)
      expect(alerts.getByRole("article")).toHaveTextContent(PLUGIN_ALERT.title)
      fireEvent.click(next)
      expect(alerts.getByRole("status")).toHaveTextContent("2 of 3")
      expect(alerts.getByRole("article")).toHaveTextContent("repository".repeat(10))
      expect(alerts.getByRole("link", { name: "GitHub connection" })).toHaveAttribute("href", "/settings/github")
      expect(alerts.getByRole("link", { name: "Open settings" })).toHaveAttribute("href", "/settings")
      expect(window.localStorage.getItem("syrus.system_alert_dismissals")).toBeNull()
    })

    it("keeps action errors on the alert that failed", async () => {
      vi.spyOn(window, "fetch").mockImplementation(async (input) => (String(input) === "/retry" ? jsonResponse({}, 422) : jsonResponse(chatsIndexPayload())))
      const actions = [{ text: "Retry", method: "post", path: "/retry" }]
      renderAppChrome(undefined, {
        bootstrap: bootstrapPayload({
          system_alerts: [
            { ...github, actions },
            { ...info, actions }
          ]
        })
      })
      const alerts = within(screen.getByRole("region", { name: "System alerts" }))
      fireEvent.click(alerts.getByRole("button", { name: "Retry" }))
      expect(await alerts.findByText("Action failed.")).toBeVisible()
      fireEvent.click(alerts.getByRole("button", { name: "Next system alert" }))
      expect(alerts.getByText(info.message)).toBeVisible()
      expect(alerts.queryByText("Action failed.")).toBeNull()
      expect(alerts.getByRole("button", { name: "Retry" })).toBeEnabled()
    })

    it("tracks a later alert by ID across refreshes and falls back when it recovers", async () => {
      const queryClient = new QueryClient()
      const updated = { ...info, message: "Sync retrying." }
      mockBootstrap([
        bootstrapPayload({ system_alerts: [github, updated, { ...info, id: "other", dismissal_key: "other" }] }),
        bootstrapPayload({ system_alerts: [github] })
      ])
      renderAppChrome(undefined, { queryClient, bootstrap: bootstrapPayload({ system_alerts: [PLUGIN_ALERT, github, info] }) })
      const alerts = within(screen.getByRole("region", { name: "System alerts" }))
      fireEvent.click(alerts.getByRole("button", { name: "Previous system alert" }))
      await queryClient.refetchQueries({ queryKey: ["bootstrap"] })
      expect(await alerts.findByText(updated.message)).toBeVisible()
      expect(alerts.getByRole("status")).toHaveTextContent("2 of 3")
      await queryClient.refetchQueries({ queryKey: ["bootstrap"] })
      expect(await alerts.findByText(/GitHub could not reach/)).toBeVisible()
      expect(alerts.queryByRole("status")).toBeNull()
      expect(alerts.queryByRole("button", { name: /next|previous/i })).toBeNull()
    })

    it("removes the banner after a recovery refetch and stops polling", async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true })
      const bootstrap = mockBootstrap([bootstrapPayload({ system_alerts: [] })])
      window.localStorage.removeItem("syrus.system_alert_dismissals")

      renderAppChrome(<div>Settings</div>, {
        bootstrap: bootstrapPayload({ system_alerts: [PLUGIN_ALERT] })
      })
      expect(screen.getByText("Plugin fleet has not converged.")).toBeInTheDocument()

      await act(async () => {
        await vi.runOnlyPendingTimersAsync()
      })
      await waitFor(() => expect(screen.queryByText("Plugin fleet has not converged.")).not.toBeInTheDocument())
      expect(screen.queryByRole("region", { name: "System alerts" })).toBeNull()
      const callsAfterRecovery = bootstrap.count()
      expect(callsAfterRecovery).toBeGreaterThan(0)

      // A recovered instance must stay quiet for the next two minutes.
      await act(async () => {
        await vi.advanceTimersByTimeAsync(120_000)
      })
      expect(bootstrap.count()).toBe(callsAfterRecovery)
    })

    it("keeps a dismissed alert hidden across refreshes while it remains active", async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true })
      window.localStorage.removeItem("syrus.system_alert_dismissals")
      const bootstrap = mockBootstrap([bootstrapPayload({ system_alerts: [PLUGIN_ALERT, github, info] })])

      renderAppChrome(<div>Settings</div>, {
        bootstrap: bootstrapPayload({ system_alerts: [PLUGIN_ALERT, github, info] })
      })
      fireEvent.click(screen.getByRole("button", { name: /dismiss/i }))
      expect(screen.queryByText("Plugin fleet has not converged.")).not.toBeInTheDocument()

      expect(within(screen.getByRole("region", { name: "System alerts" })).getByRole("status")).toHaveTextContent("1 of 2")
      // Exercise consecutive refreshes with the same dismissal fingerprint.
      for (let refresh = 0; refresh < 2; refresh++) {
        const before = bootstrap.count()
        await act(async () => {
          await vi.runOnlyPendingTimersAsync()
        })
        expect(screen.getByText(/GitHub could not reach/)).toBeVisible()
        expect(screen.getByText("1 of 2")).toBeVisible()
        expect(bootstrap.count()).toBeGreaterThan(before)
        expect(screen.queryByText("Plugin fleet has not converged.")).not.toBeInTheDocument()
      }
    })
  })

  it("removes a resolved system alert without refetching bootstrap", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/credentials/recheck_provider_availability") {
        return Promise.resolve(jsonResponse({}))
      }
      if (path === "/api/v1/app/chats") return Promise.resolve(jsonResponse(chatsIndexPayload()))

      return Promise.reject(new Error(`Unexpected fetch: ${path} ${init?.method ?? "GET"}`))
    })

    renderAppChrome(<div>Settings</div>, {
      initialEntries: ["/settings/agent"],
      bootstrap: bootstrapPayload({
        system_alerts: [
          {
            id: "provider_auth:claude:1",
            dismissal_key: "provider_auth:claude:1:2026-09-10T00:00:00Z",
            severity: "alarm",
            title: "Claude sign-in expired.",
            message: "Claude authentication failed for this account.",
            action_steps: ["Reconnect Claude here or open agent settings."],
            cta: null,
            actions: [{ text: "Recheck Claude", method: "post", path: "/api/v1/app/credentials/recheck_provider_availability", params: { provider: "claude" } }]
          },
          PLUGIN_ALERT
        ]
      })
    })

    expect(screen.getByText("Claude sign-in expired.")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Recheck Claude" }))

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "POST", "/api/v1/app/credentials/recheck_provider_availability").body).toMatchObject({ provider: "claude" })
    })
    await waitFor(() => {
      expect(screen.queryByText("Claude sign-in expired.")).not.toBeInTheDocument()
    })
    expect(screen.getByText(PLUGIN_ALERT.title)).toBeVisible()
    expect(screen.queryByRole("button", { name: "Next system alert" })).toBeNull()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/bootstrap", expect.anything())
  })

  it("opens a provider-scoped reauthorization modal from an auth system alert", async () => {
    vi.spyOn(window, "open").mockReturnValue({} as Window)
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/credentials/test_claude_cli") {
        return Promise.resolve(
          jsonResponse({
            credential_test: {
              credential: "claude_oauth_token",
              ok: false,
              message: "Claude is not authenticated on this machine yet.",
              details: {}
            }
          })
        )
      }
      if (path === "/api/v1/app/credentials/claude_oauth_start") {
        return Promise.resolve(jsonResponse({ authorize_url: "https://claude.ai/oauth/authorize?state=abc" }))
      }
      if (path === "/api/v1/app/credentials/claude_oauth_exchange") {
        return Promise.resolve(
          jsonResponse({
            credential_test: {
              credential: "claude_oauth_token",
              ok: true,
              message: "Claude OAuth token is valid.",
              details: {}
            }
          })
        )
      }
      if (path === "/api/v1/app/chats") return Promise.resolve(jsonResponse(chatsIndexPayload()))
      if (path === "/api/v1/app/bootstrap") return Promise.resolve(jsonResponse(bootstrapPayload({ system_alerts: [] })))
      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/dashboard" && url.searchParams.get("section") === "chrome") {
        return Promise.resolve(jsonResponse(dashboardChromePayload({ subject: "job" })))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div>Dashboard</div>, {
      initialEntries: ["/dashboard"],
      bootstrap: bootstrapPayload({
        system_alerts: [
          {
            id: "provider_auth:claude:1",
            dismissal_key: "provider_auth:claude:1:2026-09-10T00:00:00Z",
            severity: "alarm",
            title: "Claude sign-in expired.",
            message: "Claude authentication failed for this account.",
            action_steps: ["Reconnect Claude here or open agent settings."],
            cta: { text: "Open agent settings", path: "/settings/agent" },
            actions: [
              { text: "Reauthorize Claude", kind: "reauthorize_provider", provider: "claude" },
              { text: "Recheck Claude", method: "post", path: "/api/v1/app/credentials/recheck_provider_availability", params: { provider: "claude" } }
            ]
          }
        ]
      })
    })

    fireEvent.click(screen.getByRole("button", { name: "Reauthorize Claude" }))

    const dialog = await screen.findByRole("dialog", { name: "Claude sign-in expired." })
    expect(within(dialog).getByRole("button", { name: /Authorize with Claude/ })).toBeInTheDocument()
    expect(within(dialog).queryByRole("tab", { name: "Claude" })).not.toBeInTheDocument()
    expect(within(dialog).queryByRole("tab", { name: /Gemini/ })).not.toBeInTheDocument()
    expect(within(dialog).queryByRole("tab", { name: /Codex/ })).not.toBeInTheDocument()
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credentials/test_claude_cli", expect.objectContaining({ method: "POST" })))

    fireEvent.click(within(dialog).getByRole("button", { name: /Authorize with Claude/ }))
    await waitFor(() => expect(within(dialog).getByPlaceholderText("paste code here")).toBeEnabled())
    const codeInput = within(dialog).getByPlaceholderText("paste code here")
    fireEvent.change(codeInput, { target: { value: "reauth-code#state" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Connect" }))

    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Claude sign-in expired." })).not.toBeInTheDocument())
    const exchangeCall = fetchSpy.mock.calls.find(([url]) => String(url).endsWith("/claude_oauth_exchange"))
    expect(JSON.parse(exchangeCall?.[1]?.body as string)).toEqual({ code: "reauth-code#state" })
  })

  it("hides smart folder save controls in the chrome sidebar when row context is absent", async () => {
    const savedFilter = { and: [{ field: "state", op: "is", value: "open" }] }
    const chromeFilter = { and: [{ field: "kind", op: "is", value: "issue" }] }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/dashboard" && url.searchParams.get("section") === "chrome") {
        expect(url.searchParams.get("smart_folder_id")).toBe("7")
        return Promise.resolve(
          jsonResponse({
            subject: "job",
            view: "list",
            page: 1,
            per_page: 25,
            counts: { jobs: 1, epics: 0, workflows: 0 },
            preferences: {
              sort: { column: "created_at", direction: "desc" },
              visible_columns: [],
              kanban_lanes: [],
              ownership_scope: "team",
              owner_user_id: null,
              owner_id: null
            },
            controls: {
              views: ["list"],
              ownership_scopes: [],
              owners: [],
              sort_columns: [],
              sort_directions: [],
              columns: { required: [], optional: [] },
              kanban_lanes: [],
              filter_schema: [],
              filter_suggestions: []
            },
            filter: chromeFilter,
            landing_queue: { visible: false, paused: false, toggle_path: "/api/v1/app/dashboard/landing_pause" },
            ownership_scope: { scope: "team", owner_user_id: null, owner_user: null },
            ownership: { scope: "team", owner_id: null, team_user_count: 1, badges_visible: false },
            smart_folders: [
              {
                id: 7,
                name: "My work",
                key: null,
                kind: "user_defined",
                subject_type: "job",
                visibility: "user_defined",
                position: 2,
                count: 1,
                active: false,
                filter: savedFilter,
                path: "/dashboard/jobs?smart_folder_id=7"
              }
            ],
            active_smart_folder_id: null,
            setup: null,
            paths: {
              dashboard_path: "/dashboard",
              dashboard_jobs_path: "/dashboard/jobs",
              dashboard_epics_path: "/dashboard/epics",
              dashboard_workflows_path: "/dashboard/workflows",
              new_epic_path: "/epics/new",
              new_job_path: "/jobs/new",
              app_dashboard_path: "/api/v1/app/dashboard"
            }
          })
        )
      }

      if (url.pathname === "/api/v1/app/dashboard/controls") {
        return Promise.resolve(
          jsonResponse({
            subject: "job",
            controls: {
              views: ["list"],
              ownership_scopes: [],
              owners: [],
              sort_columns: [],
              sort_directions: [],
              columns: { required: [], optional: [] },
              kanban_lanes: [],
              filter_schema: [],
              filter_suggestions: []
            }
          })
        )
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Dashboard</div>, {
      initialEntries: ["/app-shell/dashboard/jobs?view=list&smart_folder_id=7"],
      bootstrap: bootstrapPayload({ feature_flags: { v2_sidebar_subject_selector: true } })
    })

    const foldersPanel = await screen.findByLabelText("Dashboard smart folders panel")
    expect(within(foldersPanel).getByRole("link", { name: "My work 1" })).toBeInTheDocument()
    expect(within(foldersPanel).queryByLabelText("Folder name")).not.toBeInTheDocument()
    expect(within(foldersPanel).queryByRole("button", { name: "Update My work" })).not.toBeInTheDocument()
    expect(within(foldersPanel).queryByRole("button", { name: "Save folder" })).not.toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalled()
  })

  it("renders plugin smart folders under an active plugin sidebar item", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/sidebar_pages") {
        return Promise.resolve(
          jsonResponse({
            pages: [
              {
                id: "design_docs",
                label: "Design Docs",
                label_key: null,
                path: "/design_docs",
                paths: ["/design_docs"],
                order: 25,
                component: "DesignDocs",
                icon: "document",
                smart_folder_api_path: "/api/v1/app/design_docs",
                smart_folder_subject: "design_doc"
              }
            ]
          })
        )
      }

      if (url.pathname === "/api/v1/app/design_docs") {
        expect(url.searchParams.get("smart_folder_id")).toBe("21")
        return Promise.resolve(
          jsonResponse({
            active_smart_folder_id: 21,
            filter: { and: [{ field: "open_comments", op: "is_true", value: null }] },
            smart_folders: [
              {
                id: 11,
                name: "Open comments",
                key: "design_docs_open_comments",
                kind: "builtin",
                subject_type: "design_doc",
                visibility: "when_present",
                position: 2,
                count: 3,
                active: false,
                filter: { and: [{ field: "open_comments", op: "is_true", value: null }] },
                path: "/design_docs?smart_folder_id=11"
              },
              {
                id: 21,
                name: "Team docs",
                key: null,
                kind: "user_defined",
                subject_type: "design_doc",
                visibility: "user_defined",
                position: 1,
                count: 4,
                active: true,
                filter: { and: [{ field: "owner_user_id", op: "is", value: "me" }] },
                path: "/design_docs?smart_folder_id=21"
              }
            ]
          })
        )
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Design Docs</div>, {
      initialEntries: ["/design_docs?smart_folder_id=21"]
    })

    expect(await screen.findByRole("link", { name: "Design Docs" })).toBeInTheDocument()
    const folderNav = await screen.findByRole("navigation", { name: "Design Docs smart folders" })
    expect(within(folderNav).getByRole("link", { name: "All design docs" })).toHaveAttribute("href", "/design_docs")
    expect(within(folderNav).getByRole("link", { name: "Open comments 3" })).toHaveAttribute("href", "/design_docs?smart_folder_id=11")

    const savedFolderNav = screen.getByRole("navigation", { name: "Design Docs smart folders saved" })
    const savedFolderLink = within(savedFolderNav).getByRole("link", { name: "Team docs 4" })
    expect(savedFolderLink).toHaveAttribute("href", "/design_docs?smart_folder_id=21")
    expect(within(savedFolderNav).queryByRole("button", { name: "Manage Team docs" })).not.toBeInTheDocument()
    fireEvent.mouseEnter(savedFolderLink.parentElement!)
    expect(within(savedFolderNav).getByRole("button", { name: "Manage Team docs" })).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalled()
  })

  it("omits the generic All link for a plugin page whose own smart folders already include an unfiltered one", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/sidebar_pages") {
        return Promise.resolve(
          jsonResponse({
            pages: [
              {
                id: "agent_activity.mine",
                label: "Agent Activity",
                label_key: null,
                path: "/agent_activity",
                paths: ["/agent_activity"],
                order: 35,
                component: "agent_activity/AgentActivity",
                icon: "activity",
                smart_folder_api_path: "/api/v1/app/agent_activity/sessions",
                smart_folder_subject: "agent_session",
                smart_folder_all_link: false
              }
            ]
          })
        )
      }

      if (url.pathname === "/api/v1/app/agent_activity/sessions") {
        expect(url.searchParams.get("smart_folder_id")).toBe("81")
        return Promise.resolve(
          jsonResponse({
            saved_folder_heading: "My folders",
            active_smart_folder_id: 81,
            filter: { and: [] },
            smart_folders: [
              {
                id: 81,
                name: "All",
                key: "agent_activity_all",
                kind: "builtin",
                subject_type: "agent_session",
                visibility: "always",
                position: 0,
                count: 1000,
                count_capped: true,
                active: true,
                filter: { and: [] },
                path: "/agent_activity?smart_folder_id=81"
              },
              {
                id: 82,
                name: "Running",
                key: "agent_activity_running",
                kind: "builtin",
                subject_type: "agent_session",
                visibility: "always",
                position: 1,
                count: 5,
                active: false,
                filter: { and: [{ field: "status", op: "is", value: "running" }] },
                path: "/agent_activity?smart_folder_id=82"
              }
            ]
          })
        )
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Agent Activity</div>, {
      initialEntries: ["/agent_activity?smart_folder_id=81"]
    })

    expect(await screen.findByRole("link", { name: "Agent Activity" })).toBeInTheDocument()
    const folderNav = await screen.findByRole("navigation", { name: "Agent Activity smart folders" })
    expect(screen.getByRole("heading", { name: "My folders" })).toBeVisible()
    expect(within(folderNav).queryByRole("link", { name: "All agent activity" })).not.toBeInTheDocument()
    expect(within(folderNav).getByRole("link", { name: "All 999+" })).toHaveAttribute("href", "/agent_activity?smart_folder_id=81")
    expect(within(folderNav).getByRole("link", { name: "Running 5" })).toHaveAttribute("href", "/agent_activity?smart_folder_id=82")
    expect(fetchSpy).toHaveBeenCalled()
  })

  it("renders repository smart folders under the active Repositories sidebar item instead of a page-level sidebar", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/sidebar_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }

      if (url.pathname === "/api/v1/app/repositories") {
        expect(url.searchParams.get("smart_folder_id")).toBe("2")
        return Promise.resolve(
          jsonResponse({
            active_repositories: [],
            archived_repositories: [],
            new_repository_path: "/repositories/new",
            active_smart_folder_id: 2,
            filter: { and: [] },
            message: null,
            smart_folders: [
              {
                id: 1,
                name: "All",
                i18n_key: "repositories_all",
                kind: "builtin",
                subject_type: "repository",
                visibility: "always",
                position: 0,
                count: 4,
                active: false,
                filter: { and: [] },
                path: "/repositories?smart_folder_id=1"
              },
              {
                id: 2,
                name: "Recent",
                i18n_key: "repositories_recent",
                kind: "builtin",
                subject_type: "repository",
                visibility: "always",
                position: 1,
                count: 2,
                active: true,
                filter: { and: [{ field: "last_job_activity_at", op: "within_days", value: 30 }] },
                path: "/repositories?smart_folder_id=2"
              },
              {
                id: 3,
                name: "Archived",
                i18n_key: "repositories_archived",
                kind: "builtin",
                subject_type: "repository",
                visibility: "always",
                position: 2,
                count: 1,
                active: false,
                filter: { and: [{ field: "archived", op: "is_true", value: null }] },
                path: "/repositories?smart_folder_id=3"
              }
            ]
          })
        )
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Repositories</div>, {
      initialEntries: ["/repositories?smart_folder_id=2"]
    })

    expect(await screen.findByRole("link", { name: "Repositories" })).toBeInTheDocument()
    const folderNav = await screen.findByRole("navigation", { name: "Repositories smart folders" })
    // The repositories index registers its own unfiltered "All" folder, so
    // the generic sidebar catch-all link must not be duplicated alongside it.
    expect(within(folderNav).queryByRole("link", { name: "All repositories" })).not.toBeInTheDocument()
    expect(within(folderNav).getByRole("link", { name: "All 4" })).toHaveAttribute("href", "/repositories?smart_folder_id=1")
    expect(within(folderNav).getByRole("link", { name: "Recent 2" })).toHaveAttribute("href", "/repositories?smart_folder_id=2")
    expect(within(folderNav).getByRole("link", { name: "Archived 1" })).toHaveAttribute("href", "/repositories?smart_folder_id=3")
    expect(fetchSpy).toHaveBeenCalled()
  })

  it("does not render plugin smart folders on plugin detail subroutes", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/sidebar_pages") {
        return Promise.resolve(
          jsonResponse({
            pages: [
              {
                id: "design_docs",
                label: "Design Docs",
                label_key: null,
                path: "/design_docs",
                paths: ["/design_docs"],
                order: 25,
                component: "DesignDocs",
                icon: "document",
                smart_folder_api_path: "/api/v1/app/design_docs",
                smart_folder_subject: "design_doc"
              }
            ]
          })
        )
      }

      if (url.pathname === "/api/v1/app/design_docs") {
        return Promise.reject(new Error("Detail routes should not fetch plugin smart folders."))
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Design doc detail</div>, {
      initialEntries: ["/design_docs/1"]
    })

    expect(await screen.findByRole("link", { name: "Design Docs" })).toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Design Docs smart folders" })).not.toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => String(input).includes("/api/v1/app/design_docs"))).toBe(false)
  })

  it("does not render plugin smart folders in the mobile sidebar drawer", async () => {
    const restoreMatchMedia = mockNarrowViewport()
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/sidebar_pages") {
        return Promise.resolve(
          jsonResponse({
            pages: [
              {
                id: "design_docs",
                label: "Design Docs",
                label_key: null,
                path: "/design_docs",
                paths: ["/design_docs"],
                order: 25,
                component: "DesignDocs",
                icon: "document",
                smart_folder_api_path: "/api/v1/app/design_docs",
                smart_folder_subject: "design_doc"
              }
            ]
          })
        )
      }

      if (url.pathname === "/api/v1/app/design_docs") {
        return Promise.reject(new Error("Mobile sidebar should not fetch plugin smart folders."))
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    try {
      renderAppChrome(<div>Design Docs</div>, {
        initialEntries: ["/design_docs?smart_folder_id=21"]
      })

      fireEvent.click(screen.getByRole("button", { name: "Open sidebar" }))

      const drawer = mobileDrawer()
      fireEvent.click(await within(drawer).findByRole("link", { name: "Design Docs" }))

      await waitFor(() => expect(drawer).not.toBeInTheDocument())
      expect(screen.queryByRole("navigation", { name: "Design Docs smart folders" })).not.toBeInTheDocument()
      expect(fetchSpy.mock.calls.some(([input]) => String(input).includes("/api/v1/app/design_docs"))).toBe(false)
    } finally {
      restoreMatchMedia()
    }
  })

  it("highlights the clicked sidebar dashboard tab immediately, before the new subject's data finishes loading", async () => {
    let resolveEpicsFetch: (value: Response) => void = () => {}
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      const url = new URL(path, "http://example.test")
      if (url.pathname === "/api/v1/app/dashboard" && url.searchParams.get("section") === "chrome") {
        if (url.searchParams.get("subject") === "epic") {
          return new Promise((resolve) => {
            resolveEpicsFetch = resolve
          })
        }
        return Promise.resolve(jsonResponse(dashboardChromePayload({ subject: "job" })))
      }

      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Dashboard</div>, {
      initialEntries: ["/dashboard/jobs"]
    })

    const jobsTab = await screen.findByRole("link", { name: "Jobs" })
    const epicsTab = screen.getByRole("link", { name: "Epics" })
    await waitFor(() => expect(jobsTab.className).toMatch(/bg-brand\/10/))
    expect(epicsTab.className).not.toMatch(/bg-brand\/10/)

    fireEvent.click(epicsTab)

    await waitFor(() => expect(epicsTab.className).toMatch(/bg-brand\/10/))
    expect(jobsTab.className).not.toMatch(/bg-brand\/10/)

    resolveEpicsFetch(jsonResponse(dashboardChromePayload({ subject: "epic" })))
  })

  function mockChatCreation({
    defaults = { default_repository_id: 7, repositories: [] },
    id = 14,
    pending,
    fail = false
  }: { defaults?: chatsApi.NewChatPayload; id?: number; pending?: Promise<void>; fail?: boolean } = {}) {
    const requests: string[] = []
    const creations: Record<string, unknown>[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const path = new URL(String(input), window.location.origin).pathname
      requests.push(path)
      if (path === "/api/v1/app/dashboard") return jsonResponse(dashboardChromePayload({ subject: "job" }))
      if (path === "/api/v1/app/chats/new") return jsonResponse(defaults)
      if (path === "/api/v1/app/users/invitable") {
        return jsonResponse({
          users: [
            { id: 5, name: "Cicero", avatar_url: null },
            { id: 6, name: "Cato", avatar_url: null }
          ]
        })
      }
      if (path === "/api/v1/app/chats" && init?.method === "POST") {
        creations.push(JSON.parse(String(init.body ?? "{}")))
        await pending
        if (fail) return jsonResponse({ error: { message: "Creation failed" } }, 422)
        return jsonResponse({
          message: "Chat created.",
          redirect_to: `/chats/${id}`,
          chat: chatNav({ id, title: null, title_pending: false, last_message_at: null })
        })
      }
      if (path === "/api/v1/app/chats") return jsonResponse(chatsIndexPayload())
      return jsonResponse({}, 404)
    })
    return { requests, creations }
  }

  it("reuses an existing unstarted chat without creating a chat", async () => {
    const { requests, creations } = mockChatCreation()
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "recent"], {
      groups: [
        chatGroup({
          chats: [
            chatNav({
              id: 12,
              title: null,
              title_pending: true,
              chat_path: "/chats/12",
              current: false,
              last_message_at: null,
              created_at: "2026-06-01T00:00:00Z",
              updated_at: "2026-06-01T00:00:00Z"
            })
          ]
        })
      ],
      repositories: []
    })

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/12")
    })
    expect(creations).toEqual([])
    expect(requests).toContain("/api/v1/app/chats/new")
  })

  it("reuses an existing unstarted chat from a non-default active recent-chat cache", async () => {
    const { requests, creations } = mockChatCreation()
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(recentChatsQueryKey({ chat_types: ["agent", "group"] }), {
      groups: [
        chatGroup({
          chats: [
            chatNav({
              id: 12,
              title: null,
              title_pending: true,
              chat_path: "/chats/12",
              current: false,
              last_message_at: null,
              created_at: "2026-06-01T00:00:00Z",
              updated_at: "2026-06-01T00:00:00Z"
            })
          ]
        })
      ],
      repositories: []
    })

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/12")
    })
    expect(creations).toEqual([])
    expect(requests).toContain("/api/v1/app/chats/new")
  })

  it("does not reuse an archived unstarted chat from an archive-inclusive recent-chat cache", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(recentChatsQueryKey({ show_archived: true }), {
      groups: [
        chatGroup({
          chats: [
            chatNav({
              id: 12,
              title: null,
              title_pending: true,
              archived_at: "2026-11-14T12:00:00Z",
              chat_path: "/chats/12",
              current: false,
              last_message_at: null,
              created_at: "2026-06-01T00:00:00Z",
              updated_at: "2026-06-01T00:00:00Z"
            })
          ]
        })
      ],
      repositories: []
    })
    const { requests, creations } = mockChatCreation()

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/14")
    })
    expect(requests).toContain("/api/v1/app/chats/new")
    expect(creations).toHaveLength(1)
    expect(creations[0]).not.toHaveProperty("repository_id")
    expect(creations[0]).not.toHaveProperty("chat_provider")
  })

  it("creates an empty chat with the default repository and navigates to the returned chat path", async () => {
    const { requests, creations } = mockChatCreation()
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "recent"], chatsIndexPayload())

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/14")
    })
    expect(screen.queryByRole("combobox", { name: "Repository for new chat" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Remove repository from new chat" })).not.toBeInTheDocument()
    expect(requests).toContain("/api/v1/app/chats/new")
    expect(creations).toHaveLength(1)
    expect(creations[0]).not.toHaveProperty("repository_id")
    expect(creations[0]).not.toHaveProperty("chat_provider")
    expect(queryClient.getQueryData<ChatsIndexPayload>(["chats", "recent"])?.groups[0].chats[0].id).toBe(14)
  })

  it("creates a repositoryless empty chat from the General recent-chat quick-start", async () => {
    const { requests, creations } = mockChatCreation()
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            key: "general",
            label: "General",
            repository_id: null,
            group_by: "repository",
            group_value: null,
            chats: [
              chatNav({
                id: 12,
                title: null,
                title_pending: true,
                chat_path: "/chats/12",
                current: false,
                last_message_at: null,
                created_at: "2026-06-01T00:00:00Z",
                updated_at: "2026-06-01T00:00:00Z"
              })
            ]
          })
        ]
      })
    )

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New chat in General" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/14")
    })
    expect(requests).toContain("/api/v1/app/chats/new")
    expect(creations).toEqual([expect.objectContaining({ repository_id: null })])
  })

  it("lets the server choose defaults when only one chat provider is configured", async () => {
    const { creations } = mockChatCreation({
      defaults: {
        default_repository_id: 7,
        repositories: [],
        effective_chat_provider: "claude",
        effective_chat_provider_label: "Claude",
        chat_provider_options: [
          { value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" },
          { value: "codex", label: "Codex", configured: false, effective_provider: "codex", effective_label: "Codex" }
        ]
      }
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "recent"], chatsIndexPayload())

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/14"))
    expect(screen.queryByRole("combobox", { name: "Chat provider" })).not.toBeInTheDocument()
    expect(creations).toHaveLength(1)
    expect(creations[0]).not.toHaveProperty("repository_id")
    expect(creations[0]).not.toHaveProperty("chat_provider")
  })

  it("lets the server choose the effective provider when multiple providers are configured, without showing a provider modal", async () => {
    const { creations } = mockChatCreation({
      defaults: {
        default_repository_id: 7,
        repositories: [],
        effective_chat_provider: "codex",
        effective_chat_provider_label: "Codex",
        chat_provider_options: [
          { value: "claude", label: "Claude", configured: true, effective_provider: "claude", effective_label: "Claude" },
          { value: "codex", label: "Codex", configured: true, effective_provider: "codex", effective_label: "Codex" }
        ]
      }
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "recent"], chatsIndexPayload())

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/14"))
    expect(screen.queryByRole("combobox", { name: "Chat provider" })).not.toBeInTheDocument()
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expect(creations).toHaveLength(1)
    expect(creations[0]).not.toHaveProperty("repository_id")
    expect(creations[0]).not.toHaveProperty("chat_provider")
  })

  it("shows a notice when creating an empty chat fails", async () => {
    mockChatCreation({ fail: true })

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient: new QueryClient({ defaultOptions: { queries: { retry: false } } }),
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New Chat" }))

    expect(await screen.findByText("Unable to start chat.")).toBeInTheDocument()
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/dashboard/jobs")
  })

  it("disables New Chat while a creation request is in flight and ignores a rapid second click", async () => {
    let finishCreation!: () => void
    const pending = new Promise<void>((resolve) => {
      finishCreation = resolve
    })
    const { requests, creations } = mockChatCreation({ pending })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(["chats", "recent"], chatsIndexPayload())

    renderAppChrome(<LocationProbe />, {
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient,
      routeWrapper: true
    })

    const newChatButton = screen.getByRole("button", { name: "New Chat" })
    fireEvent.click(newChatButton)

    await waitFor(() => {
      expect(newChatButton).toBeDisabled()
    })
    fireEvent.click(newChatButton)

    await act(async () => {
      finishCreation()
    })

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/14")
    })
    expect(requests).toContain("/api/v1/app/chats/new")
    expect(creations).toHaveLength(1)
    expect(newChatButton).not.toBeDisabled()
  })

  it("opens the participant picker for New group chat and creates a group chat with the selected users", async () => {
    const { creations } = mockChatCreation({ id: 21 })

    renderAppChrome(<LocationProbe />, {
      bootstrap: bootstrapPayload({ team_user_count: 2 }),
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient: new QueryClient({ defaultOptions: { queries: { retry: false } } }),
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New group chat" }))

    const option = await screen.findByRole("option", { name: /Cicero/i })
    fireEvent.click(option)
    fireEvent.click(screen.getByRole("button", { name: "Create group chat" }))

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/21")
    })
    expect(creations).toEqual([expect.objectContaining({ participant_user_ids: [5], repository_id: null })])
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("shows an error in the picker when creating a group chat fails", async () => {
    mockChatCreation({ fail: true })

    renderAppChrome(<LocationProbe />, {
      bootstrap: bootstrapPayload({ team_user_count: 2 }),
      initialEntries: ["/app-shell/dashboard/jobs"],
      queryClient: new QueryClient({ defaultOptions: { queries: { retry: false } } }),
      routeWrapper: true
    })

    fireEvent.click(screen.getByRole("button", { name: "New group chat" }))
    fireEvent.click(await screen.findByRole("option", { name: /Cicero/i }))
    fireEvent.click(screen.getByRole("button", { name: "Create group chat" }))

    expect(await screen.findByText("Unable to start chat.")).toBeInTheDocument()
    expect(screen.getByRole("dialog")).toBeInTheDocument()
  })

  it("hides the New group chat button on single-user instances", () => {
    renderAppChrome()

    expect(screen.queryByRole("button", { name: "New group chat" })).not.toBeInTheDocument()
  })
})

describe("AppChromeV2 mobile chat scroll containment", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("renders main with overflow-hidden and flex-col on a chat route at mobile widths", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div data-testid="chat-body">Chat body</div>, { initialEntries: ["/chats/5"] })

      const main = screen.getByTestId("app-scroll-pane")
      expect(main).toHaveClass("flex", "flex-col", "overflow-hidden")
      expect(main).not.toHaveClass("overflow-auto")
    } finally {
      restoreMatchMedia()
    }
  })

  it("leaves main as overflow-auto for a chat route at desktop widths", () => {
    renderAppChrome(<div data-testid="chat-body">Chat body</div>, { initialEntries: ["/chats/5"] })

    const main = screen.getByTestId("app-scroll-pane")
    expect(main).toHaveClass("overflow-auto")
    expect(main).not.toHaveClass("overflow-hidden")
  })

  it("keeps an open tool presentation mounted across the desktop breakpoint", () => {
    const viewport = mockResponsiveViewport(true)

    try {
      renderAppChrome(<div data-testid="chat-body">Chat body</div>, { initialEntries: ["/chats/5"] })
      act(() =>
        window.dispatchEvent(
          new CustomEvent("syrus:tool-presentation", {
            detail: { chat_session_id: 5, title: "Pipeline", path: "/repositories/2/plugin/sdlc-pipeline?q=x" }
          })
        )
      )
      expect(screen.getByRole("dialog", { name: "Pipeline" })).toBeInTheDocument()

      act(() => viewport.setDesktop(false))

      expect(screen.getByTestId("mobile-chat-content-shell")).toBeInTheDocument()
      expect(screen.getByRole("dialog", { name: "Pipeline" })).toBeInTheDocument()
      expect(screen.getByTitle("Pipeline")).toHaveAttribute("src", "/repositories/2/plugin/sdlc-pipeline?q=x&syrus_presentation=embedded")
    } finally {
      viewport.restore()
    }
  })

  it("removes redundant application chrome from embedded tool presentations", () => {
    renderAppChrome(<div data-testid="pipeline-presentation">Pipeline presentation</div>, {
      initialEntries: ["/repositories/2/plugin/sdlc-pipeline?q=x&syrus_presentation=embedded"]
    })

    expect(screen.getByTestId("embedded-presentation-root")).toContainElement(screen.getByTestId("pipeline-presentation"))
    expect(screen.queryByTestId("app-chrome-root")).not.toBeInTheDocument()
    expect(screen.queryByTestId("desktop-sidebar")).not.toBeInTheDocument()
    expect(screen.queryByTestId("mobile-app-header")).not.toBeInTheDocument()
  })

  it("leaves main as overflow-auto for a non-chat route even at mobile widths", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"] })

      const main = screen.getByTestId("app-scroll-pane")
      expect(main).toHaveClass("overflow-auto")
      expect(main).not.toHaveClass("overflow-hidden")
    } finally {
      restoreMatchMedia()
    }
  })

  it("never renders a scroll-triggered duplicate of the mobile brand/bell buttons", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div data-testid="chat-body">Chat body</div>, { initialEntries: ["/chats/5"] })

      const main = screen.getByTestId("app-scroll-pane")
      fireEvent.scroll(main, { target: { scrollTop: 100 } })

      expect(screen.getAllByLabelText("Open sidebar")).toHaveLength(1)
      expect(screen.getAllByLabelText("Open sidebar")[0].className).not.toContain("fixed")
    } finally {
      restoreMatchMedia()
    }
  })

  it("auto-hides the complete mobile chat header stack on downward chat scroll and reveals it on upward scroll or background tap", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<MobileChatHeaderTestDriver />, {
        initialEntries: ["/chats/5"],
        bootstrap: bootstrapPayload({
          current_user: { ...bootstrapPayload().current_user!, mobile_chat_auto_hide_header: true }
        })
      })

      const header = screen.getByTestId("mobile-app-header")
      expect(header).toHaveStyle({ transform: "translateY(-0px)" })

      fireEvent.scroll(screen.getByTestId("chat-message-stream"), { target: { scrollTop: 100 } })
      expect(header).toHaveStyle({ opacity: "0", transform: "translateY(-72px)" })
      expect(header).not.toHaveStyle({ marginBottom: "-72px" })
      const hiddenButton = screen.getByTestId("mobile-chat-hidden-header-sidebar-button")
      expect(hiddenButton).toHaveAccessibleName("Open sidebar")
      expect(hiddenButton).toHaveClass("fixed", "rounded-full", "bg-gray-950", "text-white")

      fireEvent.scroll(screen.getByTestId("chat-message-stream"), { target: { scrollTop: 60 } })
      expect(header).toHaveStyle({ transform: "translateY(-0px)" })

      fireEvent.scroll(screen.getByTestId("chat-message-stream"), { target: { scrollTop: 120 } })
      expect(header).toHaveStyle({ transform: "translateY(-72px)" })
      fireEvent.click(screen.getByTestId("chat-message-stream"))
      expect(header).toHaveStyle({ transform: "translateY(-0px)" })
    } finally {
      restoreMatchMedia()
    }
  })

  it("ignores tiny mobile chat header scroll deltas", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<MobileChatHeaderTestDriver />, {
        initialEntries: ["/chats/5"],
        bootstrap: bootstrapPayload({
          current_user: { ...bootstrapPayload().current_user!, mobile_chat_auto_hide_header: true }
        })
      })

      const stream = screen.getByTestId("chat-message-stream")
      const header = screen.getByTestId("mobile-app-header")

      fireEvent.scroll(stream, { target: { scrollTop: 6 } })
      expect(header).toHaveStyle({ transform: "translateY(-0px)" })

      fireEvent.scroll(stream, { target: { scrollTop: 100 } })
      expect(header).toHaveStyle({ transform: "translateY(-72px)" })

      fireEvent.scroll(stream, { target: { scrollTop: 94 } })
      expect(header).toHaveStyle({ transform: "translateY(-72px)" })

      fireEvent.scroll(stream, { target: { scrollTop: 40 } })
      expect(header).toHaveStyle({ transform: "translateY(-0px)" })
    } finally {
      restoreMatchMedia()
    }
  })

  it("does not auto-hide the mobile chat header when the preference is disabled", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<MobileChatHeaderTestDriver />, { initialEntries: ["/chats/5"] })

      fireEvent.scroll(screen.getByTestId("chat-message-stream"), { target: { scrollTop: 300 } })

      expect(screen.getByTestId("mobile-app-header")).not.toHaveStyle({ transform: "translateY(-72px)" })
      expect(screen.queryByTestId("mobile-chat-hidden-header-sidebar-button")).not.toBeInTheDocument()
    } finally {
      restoreMatchMedia()
    }
  })

  it("does not auto-hide the chat header on desktop even when the preference is enabled", () => {
    renderAppChrome(<MobileChatHeaderTestDriver />, {
      initialEntries: ["/chats/5"],
      bootstrap: bootstrapPayload({
        current_user: { ...bootstrapPayload().current_user!, mobile_chat_auto_hide_header: true }
      })
    })

    fireEvent.scroll(screen.getByTestId("chat-message-stream"), { target: { scrollTop: 300 } })

    expect(screen.getByTestId("mobile-app-header")).not.toHaveStyle({ transform: "translateY(-72px)" })
    expect(screen.queryByTestId("mobile-chat-hidden-header-sidebar-button")).not.toBeInTheDocument()
  })
})

describe("AppChromeV2 mobile header pinning", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("pins the mobile top bar with sticky classes on a non-chat route", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

      const topBar = screen.getByTestId("mobile-app-header")
      expect(topBar).not.toBeNull()
      expect(topBar).toHaveClass("sticky", "top-0")
    } finally {
      restoreMatchMedia()
    }
  })

  it("layers mobile chrome over Job review content and updates the shared visible inset", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Job review diff</div>, {
        initialEntries: ["/jobs/42?tab=review"],
        bootstrap: bootstrapPayload({
          current_user: { ...bootstrapPayload().current_user!, mobile_chat_auto_hide_header: true }
        })
      })

      const scrollPane = screen.getByTestId("app-scroll-pane")
      const topBar = screen.getByTestId("mobile-app-header")
      expect(topBar).not.toBeNull()
      expect(topBar).toHaveClass("sticky", "top-0")
      expect(topBar).toHaveClass("bg-white", "dark:bg-gray-950", "shadow-[0_1px_0_0_#fff]", "dark:shadow-[0_1px_0_0_#030712]")
      expect(scrollPane).toHaveClass("overflow-auto")
      expect(scrollPane).not.toHaveClass("overflow-hidden")
      expect(scrollPane.style.getPropertyValue("--mobile-chrome-visible-top-inset")).toBe("72px")

      fireEvent.wheel(scrollPane, { deltaY: 100 })
      fireEvent.scroll(scrollPane, { target: { scrollTop: 100 } })

      expect(screen.getByTestId("mobile-app-header")).toHaveStyle({ opacity: "0", transform: "translateY(-72px)" })
      expect(scrollPane.style.getPropertyValue("--mobile-chrome-visible-top-inset")).toBe("0px")

      fireEvent.wheel(scrollPane, { deltaY: -100 })
      fireEvent.scroll(scrollPane, { target: { scrollTop: 20 } })

      expect(screen.getByTestId("mobile-app-header")).toHaveStyle({ transform: "translateY(-0px)" })
      expect(scrollPane.style.getPropertyValue("--mobile-chrome-visible-top-inset")).toBe("72px")
    } finally {
      restoreMatchMedia()
    }
  })

  it("uses the measured mobile bar height even when it is shorter than the startup fallback", async () => {
    const restoreMatchMedia = mockNarrowViewport()
    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockReturnValue({
      bottom: 70,
      height: 70,
      left: 0,
      right: 402,
      top: 0,
      width: 402,
      x: 0,
      y: 0,
      toJSON: () => ({})
    })
    vi.stubGlobal(
      "ResizeObserver",
      class ResizeObserverStub {
        constructor(callback: ResizeObserverCallback) {
          callback([], this as unknown as ResizeObserver)
        }

        disconnect() {}
        observe() {}
        unobserve() {}
      }
    )

    try {
      renderAppChrome(<div>Job review diff</div>, { initialEntries: ["/jobs/42?tab=review"] })

      await waitFor(() => {
        expect(screen.getByTestId("app-scroll-pane").style.getPropertyValue("--mobile-chrome-visible-top-inset")).toBe("70px")
      })
    } finally {
      restoreMatchMedia()
      vi.unstubAllGlobals()
    }
  })

  it("positions the mobile top bar as an absolute chrome layer on chat routes", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div data-testid="chat-body">Chat body</div>, { initialEntries: ["/chats/5"] })

      const topBar = screen.getByTestId("mobile-app-header")
      expect(topBar).not.toBeNull()
      expect(topBar).toHaveClass("absolute", "top-0")
      expect(topBar).toHaveClass("bg-white", "dark:bg-gray-950", "shadow-[0_1px_0_0_#fff]", "dark:shadow-[0_1px_0_0_#030712]")
      expect(topBar).not.toHaveClass("sticky")
    } finally {
      restoreMatchMedia()
    }
  })

  it("keeps mobile chat content at the viewport top under the absolute header", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div data-testid="chat-body">Chat body</div>, {
        initialEntries: ["/chats/5"],
        bootstrap: bootstrapPayload({
          flash: { alert: "Deployment is paused.", notice: null },
          system_alerts: [
            {
              id: "provider_auth:claude:1",
              dismissal_key: "provider_auth:claude:1:2026-09-10T00:00:00Z",
              severity: "alarm",
              title: "Claude sign-in expired.",
              message: "Claude authentication failed for this account.",
              action_steps: [],
              cta: null,
              actions: []
            }
          ]
        })
      })

      const scrollPane = screen.getByTestId("app-scroll-pane")
      expect(scrollPane.style.getPropertyValue("--mobile-chat-app-header-height")).toBe("72px")

      const contentLayer = screen.getByTestId("mobile-chat-content-shell")
      expect(contentLayer).toHaveClass("flex", "min-h-0", "flex-1", "flex-col")
      expect(contentLayer.className).not.toContain("pt-[var(--mobile-chat-app-header-height")
      expect(contentLayer.className).not.toContain("pt-[var(--mobile-chat-top-inset")
      expect(contentLayer).toContainElement(screen.getByText("Claude sign-in expired."))
      expect(screen.getByText("Deployment is paused.")).toBeInTheDocument()
    } finally {
      restoreMatchMedia()
    }
  })

  it("keeps the mobile top bar mounted (not scrolled away) after scrolling a non-chat page", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

      const main = screen.getByTestId("app-scroll-pane")
      fireEvent.scroll(main, { target: { scrollTop: 800 } })

      const topBar = screen.getByTestId("mobile-app-header")
      expect(topBar).toHaveClass("sticky", "top-0")
    } finally {
      restoreMatchMedia()
    }
  })

  it("pins the mobile top bar horizontally when page content overflows wider than the viewport", () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div className="w-[80rem]">Oversized page content</div>, { initialEntries: ["/dashboard/jobs"] })

      const main = screen.getByTestId("app-scroll-pane")
      fireEvent.scroll(main, { target: { scrollLeft: 320 } })

      const topBar = screen.getByTestId("mobile-app-header")
      expect(topBar).toHaveClass("sticky", "left-0", "right-0", "max-w-[100vw]", "overflow-hidden")
      expect(within(topBar as HTMLElement).getByRole("button", { name: "Report a bug" })).toBeInTheDocument()
    } finally {
      restoreMatchMedia()
    }
  })

  it("gives the mobile sidebar-open button a visible menu icon, not just the wordmark", () => {
    // The button previously wrapped only the Syrus logo/name with no icon
    // affordance, so nothing signaled it opens navigation on mobile.
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

      const openSidebarButton = screen.getByRole("button", { name: "Open sidebar" })
      expect(openSidebarButton.querySelector("svg")).not.toBeNull()
    } finally {
      restoreMatchMedia()
    }
  })

  it("keeps the menu icon next to the wordmark once the mobile drawer opens, so it doesn't shift left", () => {
    // The drawer's own header previously rendered only the wordmark with no
    // leading icon, so opening the sidebar made the hamburger look like it
    // had vanished and the wordmark jump to the left.
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

      fireEvent.click(screen.getByRole("button", { name: "Open sidebar" }))

      const drawer = mobileDrawer()
      expect(drawer).not.toBeNull()
      expect(within(drawer).getByText("Syrus").closest("div")?.querySelector("svg")).not.toBeNull()
    } finally {
      restoreMatchMedia()
    }
  })

  it("keeps the account footer fixed outside the single bounded mobile scroll region", async () => {
    const restoreMatchMedia = mockNarrowViewport()
    window.syrusShell = {
      getState: vi.fn().mockResolvedValue({
        updateReadyVersion: "0.1.3",
        claudeDetected: false,
        skillInstalled: false,
        skillOfferDismissed: false
      }),
      onStateChanged: vi.fn().mockReturnValue(() => {}),
      relaunchToUpdate: vi.fn(),
      installSkill: vi.fn().mockResolvedValue({ ok: true, message: "" }),
      dismissSkillOffer: vi.fn()
    }
    mockMaintenanceSidebar([maintenanceTask()])

    try {
      renderAppChrome(<div>Jobs list</div>, {
        bootstrap: bootstrapPayload({ team_user_count: 3 }),
        initialEntries: ["/dashboard/jobs"]
      })
      fireEvent.click(screen.getByRole("button", { name: "Open sidebar" }))

      const drawer = mobileDrawer()
      const scrollRegion = drawer.querySelector('[data-mobile-drawer-scroll-region="true"]') as HTMLElement
      const pinnedActions = drawer.querySelector('[data-sidebar-pinned-actions="new-chat"]') as HTMLElement
      const newChat = within(drawer).getByRole("button", { name: "New Chat" })
      const newGroupChat = within(drawer).getByRole("button", { name: "New group chat" })
      const search = within(drawer).getByRole("searchbox")
      const maintenance = await within(drawer).findByText("Repair stale indexes")
      const notices = await within(drawer).findByTestId("shell-notices")
      const account = within(drawer).getByRole("navigation", { name: "Account" })

      const footer = drawer.querySelector('[data-sidebar-account-footer="true"]') as HTMLElement
      const root = scrollRegion.parentElement as HTMLElement

      expect(scrollRegion).toHaveClass("min-h-0", "flex-1", "overflow-y-auto")
      expect(drawer.querySelectorAll('[data-mobile-drawer-scroll-region="true"]')).toHaveLength(1)
      expect(root).toHaveClass("flex", "flex-col", "h-full")
      expect(root).not.toHaveClass("overflow-y-auto")
      expect(scrollRegion).not.toContainElement(within(drawer).getByRole("button", { name: "Close sidebar" }))
      expect(scrollRegion).not.toContainElement(newChat)
      expect(footer.parentElement).toBe(root)
      expect(footer).toHaveClass("shrink-0")
      expect(footer.className).toContain("safe-area-inset-bottom")
      expect(footer).toContainElement(account)
      expect(scrollRegion).not.toContainElement(account)
      expect(scrollRegion).not.toContainElement(footer)
      expect(scrollRegion).toContainElement(newGroupChat)
      expect(scrollRegion).toContainElement(search)
      expect(scrollRegion).toContainElement(maintenance)
      expect(scrollRegion).toContainElement(notices)
      expect(pinnedActions).toHaveClass("shrink-0")
      expect(pinnedActions.parentElement).toBe(root)
      expect(pinnedActions).toContainElement(newChat)
      expect(pinnedActions).not.toContainElement(newGroupChat)
      expect(pinnedActions).not.toContainElement(search)
      expect(pinnedActions).not.toContainElement(maintenance)

      // The account popup opens upward from the fixed footer, outside any overflow clip.
      const accountButton = within(account).getAllByRole("button")[0]
      fireEvent.click(accountButton)
      const popup = footer.querySelector(".bottom-full") as HTMLElement
      expect(popup).not.toBeNull()
      expect(scrollRegion).not.toContainElement(popup)
      expect(within(popup).getAllByRole("link").length + within(popup).getAllByRole("button").length).toBeGreaterThan(0)
    } finally {
      restoreMatchMedia()
    }
  })

  it("keeps the account footer outside the scroll region when the middle content is very tall", async () => {
    const restoreMatchMedia = mockNarrowViewport()
    mockMaintenanceSidebar(Array.from({ length: 40 }, (_, index) => maintenanceTask({ id: index + 1, title: `Maintenance item ${index + 1}` })))

    try {
      renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })
      fireEvent.click(screen.getByRole("button", { name: "Open sidebar" }))

      const drawer = mobileDrawer()
      const scrollRegion = drawer.querySelector('[data-mobile-drawer-scroll-region="true"]') as HTMLElement
      await within(drawer).findByText("Maintenance item 40")
      const footer = drawer.querySelector('[data-sidebar-account-footer="true"]') as HTMLElement

      expect(scrollRegion).toContainElement(within(drawer).getByText("Maintenance item 40"))
      expect(scrollRegion).not.toContainElement(footer)
      expect(footer).toContainElement(within(drawer).getByRole("navigation", { name: "Account" }))
      expect(footer.parentElement).toBe(scrollRegion.parentElement)
      expect(scrollRegion.parentElement).not.toHaveClass("overflow-y-auto")
    } finally {
      restoreMatchMedia()
    }
  })
})

describe("AppChromeV2 bug report trigger placement", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
    html2canvasMock.mockClear()
  })

  it("renders a static, non-floating bug-report trigger next to the mobile top-bar notification bell and opens the report flow", async () => {
    const restoreMatchMedia = mockNarrowViewport()

    try {
      renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

      const topBar = screen.getByTestId("mobile-app-header") as HTMLElement
      const trigger = within(topBar).getByRole("button", { name: "Report a bug" })
      const connection = within(topBar).getByRole("link", { name: "Live updates active" })
      const notifications = within(topBar).getByRole("button", { name: "Notifications" })
      expect(trigger.className).not.toContain("fixed")
      expect(trigger).not.toHaveAttribute("draggable")
      expect(trigger.compareDocumentPosition(connection) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
      expect(connection.compareDocumentPosition(notifications) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()

      fireEvent.click(trigger)

      expect(await screen.findByRole("dialog", { name: "Report a bug" })).toBeInTheDocument()
    } finally {
      restoreMatchMedia()
    }
  })

  it("renders a static, non-floating bug-report trigger next to the desktop sidebar's notification bell and opens the report flow", async () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    const desktopSidebar = screen.getByTestId("desktop-sidebar") as HTMLElement
    expect(desktopSidebar).not.toBeNull()
    const trigger = within(desktopSidebar).getByRole("button", { name: "Report a bug" })
    const connection = within(desktopSidebar).getByRole("button", { name: "Live updates active" })
    const notifications = within(desktopSidebar).getByRole("button", { name: "Notifications" })
    expect(trigger.className).not.toContain("fixed")
    expect(trigger).not.toHaveAttribute("draggable")
    expect(trigger.compareDocumentPosition(connection) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(connection.compareDocumentPosition(notifications) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()

    fireEvent.click(trigger)

    expect(await screen.findByRole("dialog", { name: "Report a bug" })).toBeInTheDocument()
  })

  it("never renders a fixed/draggable floating bug-report button", () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    screen.getAllByRole("button", { name: "Report a bug" }).forEach((button) => {
      expect(button.className).not.toContain("fixed")
      expect(button.className).not.toContain("cursor-grab")
    })
  })

  it("opens the bug report dialog on the Cmd-B global shortcut", async () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    expect(screen.queryByRole("dialog", { name: "Report a bug" })).not.toBeInTheDocument()

    fireEvent.keyDown(window, { key: "b", metaKey: true })

    expect(await screen.findByRole("dialog", { name: "Report a bug" })).toBeInTheDocument()
  })

  it("opens the bug report dialog on the Ctrl-B global shortcut", async () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    fireEvent.keyDown(window, { key: "b", ctrlKey: true })

    expect(await screen.findByRole("dialog", { name: "Report a bug" })).toBeInTheDocument()
  })

  it("fires the bug report shortcut even while focus is inside a text field", async () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    const searchInput = screen.getByLabelText("Search Syrus")
    searchInput.focus()

    fireEvent.keyDown(searchInput, { key: "b", metaKey: true })

    expect(await screen.findByRole("dialog", { name: "Report a bug" })).toBeInTheDocument()
  })

  it("ignores a bare 'b' keypress with no modifier", () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    fireEvent.keyDown(window, { key: "b" })

    expect(screen.queryByRole("dialog", { name: "Report a bug" })).not.toBeInTheDocument()
  })

  it("pressing the shortcut again while the dialog is open with unsaved text does not clear the title/description", async () => {
    renderAppChrome(<div>Jobs list</div>, { initialEntries: ["/dashboard/jobs"] })

    fireEvent.keyDown(window, { key: "b", metaKey: true })
    const dialog = await screen.findByRole("dialog", { name: "Report a bug" })

    const titleField = within(dialog).getByLabelText("Title") as HTMLInputElement
    const descriptionField = within(dialog).getByLabelText("Description") as HTMLTextAreaElement
    fireEvent.change(titleField, { target: { value: "Unsaved title in progress" } })
    fireEvent.change(descriptionField, { target: { value: "Unsaved description in progress" } })

    fireEvent.keyDown(window, { key: "b", metaKey: true })

    expect(titleField.value).toBe("Unsaved title in progress")
    expect(descriptionField.value).toBe("Unsaved description in progress")
  })
})

describe("AppChromeV2 primary nav reordering", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("applies the operator's saved order, appending items missing from it at the end", () => {
    const bootstrap = bootstrapPayload({ team_user_count: 2 })
    bootstrap.current_user = { ...bootstrap.current_user!, sidebar_nav_order: ["dashboard"] }

    renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"], bootstrap })

    const primaryNav = screen.getByRole("navigation", { name: "Primary" })
    const labels = within(primaryNav)
      .getAllByRole("link")
      .map((link) => link.textContent)

    // "dashboard" follows the saved order; "repositories" is absent from it,
    // so it's appended at the end.
    expect(labels[0]).toBe("Dashboard")
    expect(labels).toContain("Repositories")
  })

  it("hides items listed in sidebar_nav_hidden but never dashboard", () => {
    const bootstrap = bootstrapPayload({ team_user_count: 2 })
    bootstrap.current_user = { ...bootstrap.current_user!, sidebar_nav_hidden: ["repositories", "dashboard"] }

    renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"], bootstrap })

    const primaryNav = screen.getByRole("navigation", { name: "Primary" })
    expect(within(primaryNav).getByRole("link", { name: "Dashboard" })).toBeTruthy()
    expect(within(primaryNav).queryByRole("link", { name: "Repositories" })).toBeNull()
  })

  describe("sidebar edit mode", () => {
    function enterSidebarEditMode(sidebar: HTMLElement = screen.getByTestId("sidebar-content")) {
      const accountNav = within(sidebar).getByRole("navigation", { name: "Account" })
      fireEvent.click(within(accountNav).getByRole("button", { name: "Operator" }))
      fireEvent.click(within(accountNav).getByRole("button", { name: "Customize sidebar" }))
    }

    function mockNavPatch() {
      return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
        if (String(input) === "/api/v1/app/sidebar_nav_order") {
          const body = JSON.parse(String((init as RequestInit).body))
          return Promise.resolve(jsonResponse({ sidebar_nav_order: body.order ?? [], sidebar_nav_hidden: body.hidden ?? [] }))
        }
        return Promise.reject(new Error(`Unexpected fetch: ${String(input)}`))
      })
    }

    it("enters and exits edit mode", () => {
      renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"], bootstrap: bootstrapPayload({ team_user_count: 2 }) })

      expect(screen.queryByTestId("sidebar-hidden-list")).toBeNull()
      expect(within(screen.getByTestId("sidebar-content")).queryByRole("button", { name: "Customize sidebar" })).toBeNull()
      enterSidebarEditMode()
      expect(screen.getByTestId("sidebar-hidden-list")).toBeTruthy()
      expect(screen.queryByRole("link", { name: "Profile" })).toBeNull()
      fireEvent.click(screen.getByRole("button", { name: "Done" }))
      expect(screen.queryByTestId("sidebar-hidden-list")).toBeNull()
    })

    it("gives Dashboard no hide button but every other item one", () => {
      renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"], bootstrap: bootstrapPayload({ team_user_count: 2 }) })

      enterSidebarEditMode()
      expect(screen.queryByRole("button", { name: "Hide Dashboard" })).toBeNull()
      expect(screen.getByRole("button", { name: "Hide Repositories" })).toBeTruthy()
    })

    it("hides an item optimistically, persists it, and restores it from the hidden list", async () => {
      const fetchSpy = mockNavPatch()
      const bootstrap = bootstrapPayload({ team_user_count: 2 })
      bootstrap.current_user = { ...bootstrap.current_user!, sidebar_nav_order: ["repositories", "dashboard"] }
      renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"], bootstrap })

      enterSidebarEditMode()
      fireEvent.click(screen.getByRole("button", { name: "Hide Repositories" }))

      const hiddenList = await screen.findByTestId("sidebar-hidden-list")
      await waitFor(() => expect(within(hiddenList).getByText("Repositories")).toBeTruthy())
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/sidebar_nav_order").body).toMatchObject({ hidden: ["repositories"] })
      const primaryNav = screen.getByRole("navigation", { name: "Primary" })
      expect(within(primaryNav).queryByRole("link", { name: "Repositories" })).toBeNull()

      fireEvent.click(screen.getByRole("button", { name: "Show Repositories" }))
      await waitFor(() => expect(within(primaryNav).getByRole("link", { name: "Repositories" })).toBeTruthy())
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/sidebar_nav_order").body).toMatchObject({ hidden: [] })
      expect(
        within(primaryNav)
          .getAllByRole("link")
          .map((link) => link.textContent)
          .filter((label) => label === "Repositories" || label === "Dashboard")
      ).toEqual(["Repositories", "Dashboard"])
    })

    it("keeps the edit control available after everything else is hidden", () => {
      const bootstrap = bootstrapPayload({ team_user_count: 2 })
      bootstrap.current_user = { ...bootstrap.current_user!, sidebar_nav_hidden: ["repositories"] }
      renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/dashboard"], bootstrap })

      const primaryNav = screen.getByRole("navigation", { name: "Primary" })
      expect(within(primaryNav).queryByRole("link", { name: "Repositories" })).toBeNull()
      enterSidebarEditMode()
      expect(screen.getByRole("button", { name: "Show Repositories" })).toBeTruthy()
    })

    it("enters edit mode from the mobile drawer account popup without closing the drawer", () => {
      renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"], bootstrap: bootstrapPayload({ team_user_count: 2 }) })

      fireEvent.click(within(screen.getByTestId("mobile-app-header")).getByRole("button", { name: "Open sidebar" }))
      const drawer = mobileDrawer()
      enterSidebarEditMode(drawer)

      expect(within(drawer).getByTestId("sidebar-hidden-list")).toBeTruthy()
      expect(within(drawer).getByRole("button", { name: "Close sidebar" })).toBeTruthy()
      expect(within(drawer).queryByRole("link", { name: "Profile" })).toBeNull()
    })
  })

  it("persists and caches a new order without refetching bootstrap", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/sidebar_nav_order") {
        return Promise.resolve(jsonResponse({ sidebar_nav_order: ["repositories", "dashboard"] }))
      }
      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Dashboard</div>, {
      initialEntries: ["/repositories"],
      bootstrap: bootstrapPayload({ team_user_count: 2 })
    })

    const primaryNav = screen.getByRole("navigation", { name: "Primary" })
    const repositoriesRow = within(primaryNav).getByRole("link", { name: "Repositories" })
    const dashboardRow = within(primaryNav).getByRole("link", { name: "Dashboard" })
    const dataTransfer = { dropEffect: "", effectAllowed: "", setData: vi.fn(), getData: vi.fn() }

    fireEvent.dragStart(repositoriesRow, { dataTransfer })
    fireEvent.dragOver(dashboardRow, { dataTransfer })
    fireEvent.drop(dashboardRow)
    fireEvent.dragEnd(repositoriesRow)

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/sidebar_nav_order").body).toMatchObject({ order: ["repositories", "dashboard"] })
    })
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/bootstrap", expect.anything())
  })

  it("keeps the live reorder intact when an unrelated query update re-renders the sidebar mid-drag", async () => {
    const badgedPage = {
      id: "badged.page",
      label: "Badged",
      path: "/badged",
      paths: ["/badged"],
      order: 40,
      badge_api_path: "/api/v1/app/badged/count"
    }
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/sidebar_nav_order") {
        return Promise.resolve(jsonResponse({ sidebar_nav_order: ["repositories", "dashboard", "badged.page"] }))
      }
      if (path === "/api/v1/app/bootstrap") {
        return Promise.resolve(jsonResponse(bootstrapPayload({ team_user_count: 2 })))
      }
      if (path === "/api/v1/app/sidebar_pages") {
        return Promise.resolve(jsonResponse({ pages: [badgedPage] }))
      }
      if (path === "/api/v1/app/badged/count") {
        return Promise.resolve(jsonResponse({ count: 2 }))
      }
      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    // The dragged list holds its current badges until drop. Observe the same
    // query independently so we know React processed the mid-drag update.
    function BadgeProbe() {
      const badge = useQuery<{ count: number }>({ queryKey: ["sidebar_badge", badgedPage.id], enabled: false })
      return <output>Badge count {badge.data?.count}</output>
    }
    renderAppChrome(<BadgeProbe />, {
      initialEntries: ["/repositories"],
      queryClient,
      bootstrap: bootstrapPayload({ team_user_count: 2 })
    })

    const primaryNav = screen.getByRole("navigation", { name: "Primary" })

    // Let the initial badge poll settle first, so it can't race with (and
    // clobber) the mid-drag update below.
    await waitFor(() => {
      expect(queryClient.getQueryState(["sidebar_badge", "badged.page"])?.status).toBe("success")
    })
    const badge = await within(primaryNav).findByText("2")
    expect(badge).toHaveClass("bg-danger", "text-surface")
    expect(badge).not.toHaveClass("bg-red-500", "text-white")

    const scheduleRow = within(primaryNav).getByRole("link", { name: "Repositories" })
    const dashboardRow = within(primaryNav).getByRole("link", { name: "Dashboard" })
    const dataTransfer = { dropEffect: "", effectAllowed: "", setData: vi.fn(), getData: vi.fn() }

    fireEvent.dragStart(scheduleRow, { dataTransfer })
    fireEvent.dragOver(dashboardRow, { dataTransfer })

    // Directly deliver a fresh badge poll result mid-drag, the same way the
    // real 10s refetchInterval does — it changes the number on a nav item,
    // which (pre-fix) rebuilt `navItems` with a new array reference and reset
    // the in-flight drag order out from under the user's gesture.
    act(() => {
      queryClient.setQueryData(["sidebar_badge", "badged.page"], { count: 1 })
    })

    expect(await screen.findByText("Badge count 1")).toBeInTheDocument()

    fireEvent.drop(dashboardRow)
    fireEvent.dragEnd(scheduleRow)

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/sidebar_nav_order").body).toMatchObject({ order: ["repositories", "dashboard", "badged.page"] })
    })
  })

  it("does not persist when a drag ends without moving the item", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/bootstrap") return Promise.resolve(jsonResponse(bootstrapPayload()))
      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/repositories"] })

    const primaryNav = screen.getByRole("navigation", { name: "Primary" })
    const dashboardRow = within(primaryNav).getByRole("link", { name: "Dashboard" })
    const dataTransfer = { dropEffect: "", effectAllowed: "", setData: vi.fn(), getData: vi.fn() }

    fireEvent.dragStart(dashboardRow, { dataTransfer })
    fireEvent.dragOver(dashboardRow, { dataTransfer })
    fireEvent.drop(dashboardRow)

    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/sidebar_nav_order", expect.anything())
  })

  it("resets the visible order when a drag ends without dropping on a nav item", () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/bootstrap") return Promise.resolve(jsonResponse(bootstrapPayload()))
      return Promise.reject(new Error(`Unexpected fetch: ${path}`))
    })

    renderAppChrome(<div>Dashboard</div>, {
      initialEntries: ["/repositories"],
      bootstrap: bootstrapPayload({ team_user_count: 2 })
    })

    const primaryNav = screen.getByRole("navigation", { name: "Primary" })
    const labels = () =>
      within(primaryNav)
        .getAllByRole("link")
        .map((link) => link.textContent)
        .filter((label) => label === "Dashboard" || label === "Repositories")
    expect(labels()).toEqual(["Dashboard", "Repositories"])

    const repositoriesRow = within(primaryNav).getByRole("link", { name: "Repositories" })
    const dashboardRow = within(primaryNav).getByRole("link", { name: "Dashboard" })
    const dataTransfer = { dropEffect: "", effectAllowed: "", setData: vi.fn(), getData: vi.fn() }

    fireEvent.dragStart(repositoriesRow, { dataTransfer })
    fireEvent.dragOver(dashboardRow, { dataTransfer })
    expect(labels()).toEqual(["Repositories", "Dashboard"])

    fireEvent.dragEnd(repositoriesRow)

    expect(labels()).toEqual(["Dashboard", "Repositories"])
  })
})

describe("AppChromeV2 desktop sidebar collapse", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
    vi.useRealTimers()
  })

  it("adapts the expanded header in both resize directions without duplicating actions", async () => {
    let resize: ResizeObserverCallback | undefined
    vi.stubGlobal(
      "ResizeObserver",
      class {
        callback: ResizeObserverCallback
        constructor(callback: ResizeObserverCallback) {
          this.callback = callback
        }
        observe(node: Element) {
          if (node.hasAttribute("data-sidebar-header-mode")) resize = this.callback
        }
        disconnect() {}
      }
    )

    renderAppChrome(undefined, { bootstrap: bootstrapPayload({ unread_notifications_count: 3 }) })
    const sidebar = screen.getByTestId("desktop-sidebar")
    const header = sidebar.querySelector<HTMLElement>("[data-sidebar-header-mode]")!

    expect(header).toHaveAttribute("data-sidebar-header-mode", "wide")
    expect(within(header).getByText("Syrus")).toBeInTheDocument()
    expect(within(header).getByRole("button", { name: "Report a bug" })).toBeInTheDocument()

    act(() => resize?.([{ contentRect: { width: 223 } } as ResizeObserverEntry], {} as ResizeObserver))
    expect(header).toHaveAttribute("data-sidebar-header-mode", "compact-brand")
    expect(within(header).queryByText("Syrus")).toHaveClass("sr-only")
    expect(within(header).getAllByRole("button", { name: "Report a bug" })).toHaveLength(1)

    act(() => resize?.([{ contentRect: { width: 191 } } as ResizeObserverEntry], {} as ResizeObserver))
    expect(header).toHaveAttribute("data-sidebar-header-mode", "overflow")
    expect(within(header).queryByRole("button", { name: "Report a bug" })).toBeNull()
    const more = within(header).getByRole("button", { name: /More actions/ })
    const trigger = within(sidebar).getByRole("button", { name: "Go to…" })
    expect(header).toContainElement(trigger)
    expect(trigger.nextElementSibling).toBe(more)
    fireEvent.click(trigger)
    expect(screen.getByRole("dialog", { name: "Go to" })).toBeVisible()
    fireEvent.keyDown(document, { key: "Escape" })
    expect(more).toHaveTextContent("3")
    fireEvent.click(more)
    for (const name of ["Live update status", "Approvals", "Questions", "Notifications"]) {
      expect(within(header).getByRole("menuitem", { name })).toBeInTheDocument()
    }
    expect(within(header).getByRole("menuitem", { name: "Report a bug" })).toHaveFocus()

    fireEvent.keyDown(window, { key: "Escape" })
    expect(within(header).queryByRole("menu")).toBeNull()
    expect(more).toHaveFocus()

    act(() => resize?.([{ contentRect: { width: 300 } } as ResizeObserverEntry], {} as ResizeObserver))
    expect(header).toHaveAttribute("data-sidebar-header-mode", "compact-brand")
    act(() => resize?.([{ contentRect: { width: 380 } } as ResizeObserverEntry], {} as ResizeObserver))
    expect(header).toHaveAttribute("data-sidebar-header-mode", "wide")
    expect(within(header).getByText("Syrus")).not.toHaveClass("sr-only")

    vi.unstubAllGlobals()
  })

  it("invokes every overflow action through the existing action controls", async () => {
    let resize: ResizeObserverCallback | undefined
    vi.stubGlobal(
      "ResizeObserver",
      class {
        callback: ResizeObserverCallback
        constructor(callback: ResizeObserverCallback) {
          this.callback = callback
        }
        observe(node: Element) {
          if (node.hasAttribute("data-sidebar-header-mode")) resize = this.callback
        }
        disconnect() {}
      }
    )
    renderAppChrome()
    const header = screen.getByTestId("desktop-sidebar").querySelector<HTMLElement>("[data-sidebar-header-mode]")!
    act(() => resize?.([{ contentRect: { width: 191 } } as ResizeObserverEntry], {} as ResizeObserver))
    const delegates = within(header).getByTestId("sidebar-overflow-action-delegates")

    for (const [label, name] of [
      ["Live update status", /connect|live update/i],
      ["Approvals", /approval/i],
      ["Questions", /question/i],
      ["Notifications", /notification/i]
    ] as const) {
      fireEvent.click(within(header).getByRole("button", { name: /More actions/ }))
      fireEvent.click(within(header).getByRole("menuitem", { name: label }))
      expect(within(delegates).getByRole("button", { hidden: true, name })).toHaveAttribute("aria-expanded", "true")
      if (label === "Live update status") {
        const panel = screen.getByText("No recent connection events").closest(".fixed")
        expect(panel).toBeVisible()
        expect(panel).toHaveClass("right-4", "top-16")
        expect(panel).not.toHaveClass("absolute", "left-0", "top-full")
        fireEvent.keyDown(window, { key: "Escape" })
      }
      if (label === "Notifications") {
        const panel = screen.getByRole("heading", { name: "Notifications" }).closest(".fixed")
        expect(panel).toBeVisible()
        expect(panel).toHaveClass("right-4", "top-16")
        expect(panel).not.toHaveClass("absolute", "left-0", "top-full")
      }
    }

    fireEvent.click(within(header).getByRole("button", { name: /More actions/ }))
    fireEvent.click(within(header).getByRole("menuitem", { name: "Report a bug" }))
    expect(await screen.findByRole("dialog", { name: "Report a bug" })).toBeInTheDocument()

    vi.unstubAllGlobals()
  })

  it("uses one test-channel marker in each collapsed and compact brand lockup", () => {
    vi.spyOn(navigator, "userAgent", "get").mockReturnValue("Mozilla/5.0 Electron/39.8.10 SyrusDesktop/0.1.5-test.3 SyrusDesktopChannel/test")
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")

    renderAppChrome()

    const rail = screen.getByTestId("sidebar-rail")
    const peek = screen.getByTestId("sidebar-peek")
    expect(within(rail).getAllByLabelText(/test build, isolated from your production Syrus/i)).toHaveLength(1)
    expect(within(peek).getAllByLabelText(/test build, isolated from your production Syrus/i)).toHaveLength(1)
    expect(within(rail).queryByText("Syrus Test")).toBeNull()
    expect(within(peek).queryByText("Syrus Test")).toBeNull()
  })

  it("toggles collapsed mode with a plain separator click and remembers it", () => {
    renderAppChrome(<div>Dashboard</div>, { bootstrap: bootstrapPayload({ team_user_count: 3 }) })

    const sidebar = screen.getByTestId("desktop-sidebar")
    const separator = screen.getByRole("separator", { name: "Resize sidebar" })

    expect(sidebar).toHaveStyle({ width: "240px" })

    fireEvent.click(separator)

    expect(sidebar).toHaveStyle({ width: "60px" })
    expect(window.localStorage.getItem(SIDEBAR_COLLAPSED_KEY)).toBe("true")

    const newChatButton = within(sidebar).getByRole("button", { name: "New Chat" })
    const newGroupChatButton = within(sidebar).getByRole("button", { name: "New group chat" })
    expect(newChatButton.className).toContain("p-1")
    expect(newChatButton.className).not.toContain("px-3")
    expect(newChatButton.className).not.toContain("h-[var(--control-height-md)]")
    expect(newChatButton.querySelector("svg")?.className.baseVal).toContain("shrink-0")
    expect(newGroupChatButton.className).toContain("p-1")
    expect(newGroupChatButton.className).not.toContain("px-2.5")
    expect(newGroupChatButton.className).not.toContain("h-[var(--control-height-sm)]")
    expect(newChatButton.parentElement).toBe(newGroupChatButton.parentElement)
    expect(newChatButton.parentElement?.className).toContain("flex")
    expect(newChatButton.parentElement?.className).toContain("flex-col")
    expect(newChatButton.parentElement?.className).toContain("items-center")

    fireEvent.click(separator)

    expect(sidebar).toHaveStyle({ width: "240px" })
    expect(window.localStorage.getItem(SIDEBAR_COLLAPSED_KEY)).toBe("false")
  })

  it("snaps closed and reopens when dragging the separator past the threshold", () => {
    renderAppChrome()

    const sidebar = screen.getByTestId("desktop-sidebar")
    const separator = screen.getByRole("separator", { name: "Resize sidebar" })

    fireEvent.mouseDown(separator, { clientX: 240 })
    fireEvent.mouseMove(window, { clientX: 100 })
    fireEvent.mouseUp(window, { clientX: 100 })

    expect(sidebar).toHaveStyle({ width: "60px" })
    expect(window.localStorage.getItem(SIDEBAR_COLLAPSED_KEY)).toBe("true")

    fireEvent.mouseDown(separator, { clientX: 60 })
    fireEvent.mouseMove(window, { clientX: 210 })
    fireEvent.mouseUp(window, { clientX: 210 })

    expect(sidebar).toHaveStyle({ width: "208px" })
    expect(window.localStorage.getItem(SIDEBAR_COLLAPSED_KEY)).toBe("false")
    expect(window.localStorage.getItem(SIDEBAR_WIDTH_KEY)).toBe("208")
  })

  it("opens and closes the hover peek with delayed rail hover", () => {
    vi.useFakeTimers()
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")

    renderAppChrome()

    const rail = screen.getByTestId("sidebar-rail")
    const peek = screen.getByTestId("sidebar-peek")

    expect(peek).toHaveAttribute("aria-hidden", "true")
    expect(peek).toHaveAttribute("inert")

    fireEvent.mouseEnter(rail)
    act(() => vi.advanceTimersByTime(349))
    expect(peek).toHaveAttribute("aria-hidden", "true")
    expect(peek).toHaveAttribute("inert")

    act(() => vi.advanceTimersByTime(1))
    expect(peek).toHaveAttribute("aria-hidden", "false")
    expect(peek).not.toHaveAttribute("inert")

    fireEvent.mouseLeave(rail)
    act(() => vi.advanceTimersByTime(149))
    expect(peek).toHaveAttribute("aria-hidden", "false")

    act(() => vi.advanceTimersByTime(1))
    expect(peek).toHaveAttribute("aria-hidden", "true")
    expect(peek).toHaveAttribute("inert")
  })

  it("keeps the collapsed hover rail full-height above sticky top controls and the peek", async () => {
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")
    mockMaintenanceSidebar([maintenanceTask()])

    renderAppChrome(<div>Dashboard</div>, { bootstrap: bootstrapPayload({ team_user_count: 3 }) })

    const sidebar = screen.getByTestId("desktop-sidebar")
    const peek = screen.getByTestId("sidebar-peek")
    const separator = screen.getByRole("separator", { name: "Resize sidebar" })
    const newChatButton = within(sidebar).getByRole("button", { name: "New Chat" })
    const topActionBlock = newChatButton.parentElement

    expect(within(sidebar).getByRole("button", { name: "New group chat" })).toBeInTheDocument()
    expect(await within(peek).findByText("Repair stale indexes")).toBeInTheDocument()
    expect(topActionBlock?.className).toContain("sticky")
    expect(topActionBlock?.className).toContain("z-20")
    expect(peek.className).toContain("z-30")
    expect(separator.className).toContain("absolute")
    expect(separator.className).toContain("inset-y-0")
    expect(separator.className).toContain("z-40")
    expect(separator.className).toContain("hover:bg-brand/30")
  })

  it("does not focus the closed peek search input from the global search shortcut", () => {
    vi.useFakeTimers()
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")

    renderAppChrome()

    const rail = screen.getByTestId("sidebar-rail")
    const peek = screen.getByTestId("sidebar-peek")

    fireEvent.keyDown(window, { key: "/" })
    expect(document.activeElement).toBe(document.body)

    fireEvent.mouseEnter(rail)
    act(() => vi.runOnlyPendingTimers())

    const peekSearch = within(peek).getByRole("searchbox", { name: "Search Syrus" })
    fireEvent.keyDown(window, { key: "/" })
    expect(document.activeElement).toBe(peekSearch)
  })

  it("navigates from a collapsed nav item without expanding the rail", () => {
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")

    renderAppChrome(<LocationProbe />, { initialEntries: ["/settings"] })

    const rail = screen.getByTestId("sidebar-rail")
    fireEvent.click(within(rail).getByRole("link", { name: "Dashboard" }))

    expect(screen.getByTestId("location")).toHaveTextContent("/dashboard")
    expect(screen.getByTestId("desktop-sidebar")).toHaveStyle({ width: "60px" })
    expect(window.localStorage.getItem(SIDEBAR_COLLAPSED_KEY)).toBe("true")
  })
})

describe("AppChromeV2 Go to… dialog", () => {
  beforeEach(() => window.localStorage.clear())

  it("opens one dialog from the desktop sidebar and lists sidebar destinations", () => {
    renderAppChrome(<LocationProbe />)

    expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
    const sidebar = screen.getByTestId("desktop-sidebar")
    const trigger = within(sidebar).getByRole("button", { name: /Go to…/ })
    const header = sidebar.querySelector<HTMLElement>("[data-sidebar-header-mode]")!
    expect(header).toContainElement(trigger)
    expect(trigger.nextElementSibling).toBe(within(header).getByRole("button", { name: "Report a bug" }))
    expect(trigger).toHaveAccessibleName("Go to…")
    expect(trigger).toHaveAttribute("aria-haspopup", "dialog")
    expect(trigger).toHaveAttribute("title", "Go to… (G)")
    expect(trigger).toHaveTextContent(/^$/)
    fireEvent.click(trigger)

    const dialog = screen.getByRole("dialog", { name: "Go to" })
    expect(within(dialog).getByRole("combobox", { name: "Search destinations" })).toHaveFocus()
    expect(screen.getAllByRole("dialog", { name: "Go to" })).toHaveLength(1)
    expect(within(dialog).getByRole("option", { name: /Dashboard/ })).toBeInTheDocument()
    expect(within(dialog).getByRole("option", { name: /Repositories/ })).toBeInTheDocument()
  })

  it("keeps Go to available separately from Search on the collapsed sidebar", () => {
    window.localStorage.setItem(SIDEBAR_COLLAPSED_KEY, "true")
    renderAppChrome()

    const rail = within(screen.getByTestId("sidebar-rail"))
    expect(rail.getByRole("button", { name: "Search Syrus" })).toBeInTheDocument()
    const trigger = screen.getByRole("button", { name: "Go to…" })
    expect(rail.getByRole("button", { name: "Go to…" })).toBe(trigger)
    fireEvent.click(trigger)
    expect(screen.getByRole("dialog", { name: "Go to" })).toBeInTheDocument()
  })

  it("opens on g, navigates to the canonical destination and restores focus on close", () => {
    renderAppChrome(<LocationProbe />)

    fireEvent.keyDown(document.body, { key: "g" })
    const input = screen.getByRole("combobox", { name: "Search destinations" })
    fireEvent.change(input, { target: { value: "repositories" } })
    fireEvent.keyDown(input, { key: "Enter" })

    expect(screen.getByTestId("location")).toHaveTextContent("/repositories")
    expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
  })

  it("restores focus to the trigger after Escape and keeps / out of the sidebar Search", () => {
    renderAppChrome()
    const trigger = screen.getByTestId("goto-trigger")
    trigger.focus()
    fireEvent.click(trigger)
    const dialog = screen.getByRole("dialog", { name: "Go to" })
    const tab = within(dialog).getByRole("button", { name: "All" })
    tab.focus()
    fireEvent.keyDown(tab, { key: "/" })
    expect(tab).toHaveFocus()
    fireEvent.keyDown(document, { key: "Escape" })
    expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
    expect(trigger).toHaveFocus()
  })

  it("leaves the sidebar Search shortcuts and field untouched", () => {
    renderAppChrome()

    expect(within(screen.getAllByRole("searchbox", { name: "Search Syrus" })[0].closest("form") as HTMLElement).queryByText("G")).not.toBeInTheDocument()
    const search = screen.getAllByRole("searchbox", { name: "Search Syrus" })[0]
    fireEvent.keyDown(window, { key: "/" })
    expect(search).toHaveFocus()
    fireEvent.keyDown(search, { key: "g" })
    expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
  })

  it("opens from the touch trigger on a narrow viewport, wraps focus and restores it on close", () => {
    const restoreMatchMedia = mockNarrowViewport()
    try {
      renderAppChrome(<LocationProbe />)
      const touch = screen.getByTestId("goto-trigger-touch")
      expect(screen.getByRole("button", { name: "Go to…" })).toBe(touch)
      touch.focus()
      fireEvent.click(touch)
      const dialog = screen.getByRole("dialog", { name: "Go to" })
      const optOut = within(dialog).getByRole("button", { name: "Turn off Go to shortcuts" })
      optOut.focus()
      fireEvent.keyDown(optOut, { key: "Tab" })
      expect(dialog).toContainElement(document.activeElement as HTMLElement)
      fireEvent.click(within(dialog).getByRole("button", { name: "Close" }))
      expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
      expect(touch).toHaveFocus()
    } finally {
      restoreMatchMedia()
    }
  })

  it("lists admin destinations only for admins", () => {
    const { unmount } = renderAppChrome()
    fireEvent.click(screen.getByTestId("goto-trigger"))
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "queue" } })
    expect(screen.getAllByRole("option").some((option) => option.textContent?.includes("/admin/queue") || option.textContent?.includes("Queue"))).toBe(true)
    unmount()

    const base = bootstrapPayload()
    renderAppChrome(<div>Dashboard</div>, { bootstrap: { ...base, current_user: { ...base.current_user!, admin: false } } })
    fireEvent.click(screen.getByTestId("goto-trigger"))
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "queue" } })
    const names = screen.queryAllByRole("option").map((option) => option.textContent ?? "")
    expect(names.some((name) => /queue/i.test(name))).toBe(false)
  })

  it("keeps / and Cmd/Ctrl+K inside the dialog on a chat route without touching the composer", () => {
    renderAppChrome(
      <div>
        <textarea aria-label="Chat composer" />
      </div>,
      { initialEntries: ["/chats/5"] }
    )
    const composer = screen.getByLabelText("Chat composer")
    fireEvent.keyDown(composer, { key: "g" })
    expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()

    fireEvent.keyDown(document.body, { key: "g" })
    const dialog = screen.getByRole("dialog", { name: "Go to" })
    const tab = within(dialog).getByRole("button", { name: "All" })
    tab.focus()
    fireEvent.keyDown(tab, { key: "k", ctrlKey: true })
    fireEvent.keyDown(tab, { key: "/" })
    expect(tab).toHaveFocus()
    for (const search of screen.getAllByRole("searchbox", { name: "Search Syrus" })) expect(search).not.toHaveFocus()
    expect(composer).toHaveValue("")
  })

  it("navigates sidebar destinations when no provider manifest (Global Search) is available", () => {
    const base = bootstrapPayload()
    expect(base.go_to ?? null).toBeNull()
    renderAppChrome(<LocationProbe />, { bootstrap: base })
    fireEvent.keyDown(document.body, { key: "g" })
    const input = screen.getByRole("combobox", { name: "Search destinations" })
    expect(screen.queryByRole("button", { name: "Epics" })).toBeInTheDocument()
    fireEvent.change(input, { target: { value: "dashboard" } })
    fireEvent.keyDown(input, { key: "Enter" })
    expect(screen.getByTestId("location")).toHaveTextContent("/dashboard")
  })

  describe("with live providers", () => {
    const provider = (id: string, extra: Record<string, unknown> = {}) => ({
      id,
      plugin: id.split(".")[0],
      categories: ["jobs"],
      minQueryLength: 1,
      order: 1,
      owns: ["entity:job"],
      routes: ["/jobs/:id"],
      ...extra
    })
    const row = (n: number, title: string, extra: Record<string, unknown> = {}) => ({
      id: `entity:job:${n}`,
      owner: "core.jobs",
      title,
      url: `/jobs/${n}`,
      category: "jobs",
      ...extra
    })
    const shell = (providers: unknown[], answers: Record<string, () => Promise<unknown> | unknown>) => {
      const base = bootstrapPayload()
      vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
        const url = String(input instanceof Request ? input.url : input)
        if (url.includes("/api/v1/app/navigation/favorites")) return jsonResponse({ scope: "user-a", revision: "empty", targets: [], failed: false })
        if (!url.includes("/api/v1/app/navigation/search")) return jsonResponse({})
        const body = JSON.parse(String(init?.body)) as { provider: string; scope: string }
        const answer = await answers[body.provider]?.()
        return jsonResponse({ failed: false, scope: body.scope, targets: [], ...(answer as object) })
      })
      renderAppChrome(<LocationProbe />, { bootstrap: { ...base, go_to: { scope: "user-a", tabs: [], providers } } as typeof base })
      fireEvent.keyDown(document.body, { key: "g" })
      return screen.getByRole("combobox", { name: "Search destinations" })
    }

    it("saves the footer preference for both bindings and keeps arrows and Enter available", async () => {
      const base = bootstrapPayload()
      let shortcutsEnabled = true
      vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
        const url = String(input instanceof Request ? input.url : input)
        if (url.endsWith("/navigation/shortcuts")) {
          shortcutsEnabled = JSON.parse(String(init?.body)).enabled
          return jsonResponse({ enabled: shortcutsEnabled })
        }
        if (url.endsWith("/navigation/favorites"))
          return jsonResponse({
            scope: "user-a",
            revision: "ordered",
            failed: false,
            shortcutsEnabled,
            targets: [
              { ...row(1, "First"), position: 1 },
              { ...row(2, "Second"), position: 2 }
            ]
          })
        return jsonResponse({})
      })
      renderAppChrome(<LocationProbe />, { bootstrap: { ...base, go_to: { scope: "user-a", tabs: [], providers: [provider("core.jobs")] } } as typeof base })
      fireEvent.keyDown(document.body, { key: "g" })
      const input = screen.getByRole("combobox", { name: "Search destinations" })
      await screen.findByRole("option", { name: /First/ })
      fireEvent.click(screen.getByRole("button", { name: "Turn off Go to shortcuts" }))
      await waitFor(() => expect(screen.getByRole("button", { name: "Turn on Go to shortcuts" })).toBeEnabled())
      expect(screen.getByTestId("goto-trigger")).not.toHaveAttribute("aria-keyshortcuts")
      expect(screen.getByRole("option", { name: /Second/ })).not.toHaveAttribute("aria-keyshortcuts")
      expect(fireEvent.keyDown(input, { key: "@", code: "Digit2", ctrlKey: true, shiftKey: true })).toBe(true)
      fireEvent.keyDown(input, { key: "ArrowDown" })
      fireEvent.keyDown(input, { key: "Enter" })
      expect(screen.getByTestId("location")).toHaveTextContent("/jobs/2")
      fireEvent.keyDown(document.body, { key: "g" })
      expect(screen.queryByRole("dialog", { name: "Go to" })).toBeNull()
      fireEvent.keyDown(window, { key: "?" })
      const help = screen.getByRole("dialog", { name: "Keyboard shortcuts" })
      expect(within(help).queryByText("Go to…")).toBeNull()
      fireEvent.keyDown(window, { key: "Escape" })
      fireEvent.click(screen.getByTestId("goto-trigger"))
      fireEvent.click(screen.getByRole("button", { name: "Turn on Go to shortcuts" }))
      await waitFor(() => expect(screen.getByTestId("goto-trigger")).toHaveAttribute("aria-keyshortcuts", "g"))
      fireEvent.keyDown(document, { key: "Escape" })
      fireEvent.keyDown(window, { key: "?" })
      expect(within(screen.getByRole("dialog", { name: "Keyboard shortcuts" })).getByText("Go to…")).toBeVisible()
    })

    it("shows fast results first, isolates a failing provider, and opens a late result's canonical URL", async () => {
      let release!: (value: unknown) => void
      const input = shell(
        [
          provider("core.jobs", { owns: ["entity:job"] }),
          provider("slow.jobs", { owns: ["entity:slow"] }),
          provider("broken.jobs", { owns: ["entity:broken"] })
        ],
        {
          "core.jobs": () => ({ targets: [row(1, "Landing fix")] }),
          "slow.jobs": () => new Promise((resolve) => (release = resolve)),
          "broken.jobs": () => Promise.reject(new Error("down"))
        }
      )
      fireEvent.change(input, { target: { value: "landing" } })
      const hasRow = (text: string) => screen.queryAllByRole("option").some((option) => option.textContent?.includes(text))
      await waitFor(() => expect(hasRow("Landing fix")).toBe(true), { timeout: 3000 })
      expect(screen.getByTestId("goto-dialog")).toBeInTheDocument()
      release({ targets: [{ id: "entity:slow:2", owner: "slow.jobs", title: "Landing slow", url: "/jobs/2", category: "jobs" }] })
      await waitFor(() => expect(hasRow("Landing slow")).toBe(true), { timeout: 3000 })
      fireEvent.keyDown(input, { key: "Enter" })
      expect(screen.getByTestId("location")).toHaveTextContent("/jobs/")
      expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
    })

    it("does not query a plugin whose provider is absent from the manifest and keeps pages searchable", async () => {
      const input = shell([], {})
      fireEvent.change(input, { target: { value: "dashboard" } })
      expect(await screen.findByRole("option", { name: /Dashboard/ })).toBeInTheDocument()
      const calls = vi.mocked(window.fetch).mock.calls.filter(([url]) => String(url).includes("/navigation/"))
      expect(calls).toHaveLength(0)
    })
  })

  it("keeps the G shortcut quiet after the opt-out while the trigger still works", () => {
    const base = bootstrapPayload()
    renderAppChrome(undefined, { bootstrap: { ...base, current_user: { ...base.current_user!, go_to_shortcuts_enabled: false } } })
    expect(screen.getByTestId("goto-trigger")).not.toHaveAttribute("aria-keyshortcuts")

    expect(screen.getByTestId("goto-trigger")).toHaveAttribute("title", "Go to…")
    fireEvent.keyDown(document.body, { key: "g" })
    expect(screen.queryByRole("dialog", { name: "Go to" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByTestId("goto-trigger"))
    expect(screen.getByRole("dialog", { name: "Go to" })).toBeInTheDocument()
  })
})

describe("AppChromeV2 recent chats", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("does not duplicate a main query chat when loading more chats", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/chats") {
        return Promise.resolve(
          jsonResponse(
            chatsIndexPayload({
              groups: [
                chatGroup({
                  chats: [
                    chatNav({ id: 3, title: "Newest", last_message_at: "2026-06-27T12:02:00Z" }),
                    chatNav({ id: 2, title: "Main query overlap", last_message_at: "2026-06-27T12:01:00Z" })
                  ],
                  has_more: true
                })
              ]
            })
          )
        )
      }

      if (path === "/api/v1/app/chats/more?group_by=repository&group_key=general&before_id=2") {
        return Promise.resolve(
          jsonResponse(
            moreChatsPayload({
              chats: [
                chatNav({ id: 2, title: "Main query overlap", last_message_at: "2026-06-27T12:01:00Z" }),
                chatNav({ id: 1, title: "Older loaded chat", last_message_at: "2026-06-27T12:00:00Z" })
              ],
              has_more: false
            })
          )
        )
      }

      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome()

    fireEvent.click(await screen.findByRole("button", { name: "Show more" }))

    expect(await screen.findByText("Older loaded chat")).toBeInTheDocument()
    await waitFor(() => {
      expect(screen.getAllByText("Main query overlap")).toHaveLength(1)
    })
  })

  it("renders pinned chats before unpinned chats in the sidebar", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/chats") {
        return Promise.resolve(
          jsonResponse(
            chatsIndexPayload({
              groups: [
                chatGroup({
                  chats: [
                    chatNav({ id: 2, title: "Older pinned", pinned: true, last_message_at: "2026-06-27T12:00:00Z" }),
                    chatNav({ id: 1, title: "Recent unpinned", pinned: false, last_message_at: "2026-06-27T12:02:00Z" })
                  ]
                })
              ]
            })
          )
        )
      }

      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome()

    const recentNav = await screen.findByRole("navigation", { name: "Recent chats" })
    const links = await within(recentNav).findAllByRole("link")
    expect(links.map((link) => link.textContent)).toEqual(["Older pinned", "Recent unpinned"])
    expect(within(links[0]).getByText("Older pinned").previousElementSibling?.tagName.toLowerCase()).toBe("svg")
  })

  it("shows pin and unpin actions in each chat context menu", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/chats/1" || String(input) === "/api/v1/app/chats/2") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Unpinned chat", pinned: false }), chatNav({ id: 2, title: "Pinned chat", pinned: true })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Unpinned chat" }))
    expect(await screen.findByRole("button", { name: "Pin chat" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Unpinned chat" }))

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Pinned chat" }))
    expect(await screen.findByRole("button", { name: "Unpin chat" })).toBeInTheDocument()
  })

  it("pins a chat from the context menu and patches recent chats", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/1" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ message: "Chat pinned", chat: chatNav({ id: 1, title: "Unpinned chat", pinned: true }) }))
      }

      if (path === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Unpinned chat", pinned: false })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Unpinned chat" }))
    fireEvent.click(await screen.findByRole("button", { name: "Pin chat" }))

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/chats/1").body).toMatchObject({ chat: { pinned: true } })
      const cacheData = queryClient.getQueryData<chatsApi.ChatsIndexPayload>(["chats", "recent"])
      expect(cacheData?.groups[0].chats[0].pinned).toBe(true)
    })
  })

  it("shows Mark as read on unread chat and Mark as unread on read chat", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/chats/1" || String(input) === "/api/v1/app/chats/2") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Unread chat", unread: true }), chatNav({ id: 2, title: "Read chat", unread: false })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Unread chat" }))
    expect(await screen.findByRole("button", { name: "Mark as read" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Unread chat" }))

    fireEvent.click(screen.getByRole("button", { name: "Chat actions for Read chat" }))
    expect(await screen.findByRole("button", { name: "Mark as unread" })).toBeInTheDocument()
  }, 15000)

  it("marks a chat as read from the context menu and updates the sidebar indicator", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/1/mark_read" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ chat: chatNav({ id: 1, title: "Unread chat", unread: false }) }))
      }

      if (path === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Unread chat", unread: true })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Unread chat" }))
    fireEvent.click(await screen.findByRole("button", { name: "Mark as read" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/1/mark_read", expect.objectContaining({ method: "PATCH" }))
      const cacheData = queryClient.getQueryData<chatsApi.ChatsIndexPayload>(["chats", "recent"])
      expect(cacheData?.groups[0].chats[0].unread).toBe(false)
    })
  })

  it("marks a chat as unread from the context menu and updates the sidebar indicator", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/1/mark_unread" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ chat: chatNav({ id: 1, title: "Read chat", unread: true }) }))
      }

      if (path === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Read chat", unread: false })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Read chat" }))
    fireEvent.click(await screen.findByRole("button", { name: "Mark as unread" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/1/mark_unread", expect.objectContaining({ method: "PATCH" }))
      const cacheData = queryClient.getQueryData<chatsApi.ChatsIndexPayload>(["chats", "recent"])
      expect(cacheData?.groups[0].chats[0].unread).toBe(true)
    })
  })

  it("keeps Archive Chat below the pin action in the context menu", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Menu order chat", pinned: false })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Menu order chat" }))
    const pinButton = await screen.findByRole("button", { name: "Pin chat" })
    const archiveButton = screen.getByRole("button", { name: "Archive Chat" })

    expect(Boolean(pinButton.compareDocumentPosition(archiveButton) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true)
  })

  it("renames a chat from the context menu", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/1/rename" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ message: "Chat renamed.", chat: chatNav({ id: 1, title: "New name" }) }))
      }

      if (path === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Old name" })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Old name" }))
    fireEvent.click(await screen.findByRole("button", { name: "Rename" }))

    const input = await screen.findByLabelText("Chat name")
    expect(input).toHaveValue("Old name")

    // The dialog must portal OUT of the row's `absolute … -translate-y-1/2`
    // actions wrapper: a CSS transform turns that ancestor into the containing
    // block for fixed-position descendants, clipping the overlay to the row.
    const renameDialog = screen.getByRole("dialog")
    expect(renameDialog.closest('[class*="-translate-y-1/2"]')).toBeNull()
    expect(renameDialog.parentElement?.parentElement).toBe(document.body)
    fireEvent.change(input, { target: { value: "New name" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/chats/1/rename").body).toMatchObject({ chat: { title: "New name" } })
      const cacheData = queryClient.getQueryData<chatsApi.ChatsIndexPayload>(["chats", "recent"])
      expect(cacheData?.groups[0].chats[0].title).toBe("New name")
    })
  })

  it("archives a chat from the context menu after confirmation", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/1" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse({ message: "Chat archived." }))
      }

      if (path === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Doomed chat" })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Doomed chat" }))
    fireEvent.click(await screen.findByRole("button", { name: "Archive Chat" }))

    expect(
      await screen.findByText("This archives the chat and removes its active workspace. The archived chat remains listed when archived chats are shown.")
    ).toBeInTheDocument()

    // Portaled to document.body, not nested in the transformed row wrapper
    // (which would clip/misposition the fixed overlay).
    const archiveDialog = screen.getByRole("dialog")
    expect(archiveDialog.closest('[class*="-translate-y-1/2"]')).toBeNull()
    expect(archiveDialog.parentElement?.parentElement).toBe(document.body)

    fireEvent.click(screen.getByRole("button", { name: "Archive" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats/1", expect.objectContaining({ method: "DELETE" }))
    })
    await waitFor(() => {
      expect(screen.queryByText("Doomed chat")).not.toBeInTheDocument()
    })
  })

  it("surfaces the server error when chat archival is refused", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/chats/1" && init?.method === "DELETE") {
        return Promise.resolve(
          new Response(
            JSON.stringify({
              error: { code: "turn_in_flight", message: "Cannot archive this chat while a turn is in progress. Stop the turn first." }
            }),
            { status: 409, headers: { "Content-Type": "application/json" } }
          )
        )
      }

      if (path === "/api/v1/app/chats/1") {
        return Promise.resolve(jsonResponse({ bookmarks: [] }))
      }

      if (path === "/api/v1/app/chats") {
        return Promise.resolve(jsonResponse(chatsIndexPayload()))
      }

      return Promise.resolve(jsonResponse({}))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [
          chatGroup({
            chats: [chatNav({ id: 1, title: "Busy chat" })]
          })
        ]
      })
    )

    renderAppChrome(undefined, { queryClient })

    fireEvent.click(await screen.findByRole("button", { name: "Chat actions for Busy chat" }))
    fireEvent.click(await screen.findByRole("button", { name: "Archive Chat" }))
    fireEvent.click(await screen.findByRole("button", { name: "Archive" }))

    expect(await screen.findByText("Cannot archive this chat while a turn is in progress. Stop the turn first.")).toBeInTheDocument()
  })
})

describe("SidebarSearchForm", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("populates the search field from the URL when on the search page", () => {
    renderAppChrome(<div />, {
      initialEntries: ["/app-shell/search?query=hello%20world"]
    })

    expect(screen.getByLabelText("Search Syrus")).toHaveValue("hello world")
  })

  it("populates the search field from a legacy plain q search URL", () => {
    renderAppChrome(<div />, {
      initialEntries: ["/app-shell/search?q=hello%20world"]
    })

    expect(screen.getByLabelText("Search Syrus")).toHaveValue("hello world")
  })

  it("does not populate the search field with the dashboard filter param", () => {
    renderAppChrome(<div />, {
      initialEntries: ["/app-shell/dashboard/jobs?q=eyJhbmQiOlt7ImZwZWNlIjpOYXhUZU1"]
    })

    expect(screen.getByLabelText("Search Syrus")).toHaveValue("")
  })

  it("does not auto-navigate while typing on mobile (coarse pointer)", async () => {
    vi.useFakeTimers()
    const restoreMatchMedia = mockMatchMedia(true)

    renderAppChrome(<LocationProbe />, { routeWrapper: true })

    fireEvent.change(screen.getByLabelText("Search Syrus"), { target: { value: "Re" } })

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByTestId("location")).not.toHaveTextContent("/search")

    restoreMatchMedia()
    vi.useRealTimers()
  })

  it("navigates to search on form submit on mobile (coarse pointer)", async () => {
    const restoreMatchMedia = mockMatchMedia(true)

    renderAppChrome(<LocationProbe />, { routeWrapper: true })

    const searchInput = screen.getByLabelText("Search Syrus")
    fireEvent.change(searchInput, { target: { value: "Re" } })
    fireEvent.submit(searchInput.closest("form")!)

    await waitFor(() => {
      expect(screen.getByTestId("location")).toHaveTextContent("/search?query=Re")
    })

    restoreMatchMedia()
  })

  it("auto-navigates to search after debounce while typing on desktop (fine pointer)", async () => {
    vi.useFakeTimers()
    const restoreMatchMedia = mockMatchMedia(false)

    renderAppChrome(<LocationProbe />, { routeWrapper: true })

    fireEvent.change(screen.getByLabelText("Search Syrus"), { target: { value: "Re" } })

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByTestId("location")).toHaveTextContent("/search")

    restoreMatchMedia()
    vi.useRealTimers()
  })
})

describe("chat row mode icons", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("shows planning icon by default when chat has no mode set", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 1, title: "Planning chat" })] })]
      })
    )

    renderAppChrome(undefined, { queryClient })

    await screen.findByText("Planning chat")
    expect(screen.getByTestId("mode-icon-planning")).toBeInTheDocument()
  })

  it("shows coding icon when coding_mode feature is enabled and chat mode is coding", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 1, title: "Coding chat", mode: "coding" })] })]
      })
    )

    renderAppChrome(undefined, {
      queryClient,
      bootstrap: bootstrapPayload({ feature_flags: { coding_mode: true } })
    })

    await screen.findByText("Coding chat")
    expect(screen.getByTestId("mode-icon-coding")).toBeInTheDocument()
    expect(screen.queryByTestId("mode-icon-planning")).not.toBeInTheDocument()
  })

  it("falls back to planning icon when coding_mode flag is disabled even if chat mode is coding", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 1, title: "Coding chat", mode: "coding" })] })]
      })
    )

    renderAppChrome(undefined, {
      queryClient,
      bootstrap: bootstrapPayload({ feature_flags: {} })
    })

    await screen.findByText("Coding chat")
    expect(screen.getByTestId("mode-icon-planning")).toBeInTheDocument()
    expect(screen.queryByTestId("mode-icon-coding")).not.toBeInTheDocument()
  })

  it("shows local icon when local_mode feature is enabled and chat mode is local", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 1, title: "Local chat", mode: "local" })] })]
      })
    )

    renderAppChrome(undefined, {
      queryClient,
      bootstrap: bootstrapPayload({ feature_flags: { local_mode: true } })
    })

    await screen.findByText("Local chat")
    expect(screen.getByTestId("mode-icon-local")).toBeInTheDocument()
    expect(screen.queryByTestId("mode-icon-planning")).not.toBeInTheDocument()
  })

  it("falls back to planning icon when local_mode flag is disabled even if chat mode is local", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 1, title: "Local chat", mode: "local" })] })]
      })
    )

    renderAppChrome(undefined, {
      queryClient,
      bootstrap: bootstrapPayload({ feature_flags: {} })
    })

    await screen.findByText("Local chat")
    expect(screen.getByTestId("mode-icon-planning")).toBeInTheDocument()
    expect(screen.queryByTestId("mode-icon-local")).not.toBeInTheDocument()
  })

  it("keeps status dots in a reserved slot that becomes invisible when the action menu appears", async () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    queryClient.setQueryData(
      ["chats", "recent"],
      chatsIndexPayload({
        groups: [chatGroup({ chats: [chatNav({ id: 1, title: "Active chat", turn_in_flight: true })] })]
      })
    )

    renderAppChrome(undefined, { queryClient })

    await screen.findByText("Active chat")
    const activityMarker = screen.getByTestId("agent-replying-marker")
    const markerSlot = activityMarker.closest("[data-testid='recent-chat-marker-slot']")
    expect(markerSlot).toHaveClass("h-6", "min-w-6", "group-hover/recent-chat:invisible")
    expect(markerSlot).not.toHaveClass("hidden")
  })
})

describe("AdminNav grouped navigation", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("renders group section headers in the admin nav on admin paths", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, { initialEntries: ["/admin"] })

    // Desktop sidebar and mobile accordion both render group headers; use *All* queries.
    await screen.findAllByText("Operations")
    expect(screen.queryAllByText("Observability").length).toBeGreaterThan(0)
    expect(screen.queryAllByText("Users & Access").length).toBeGreaterThan(0)
    expect(screen.queryAllByText("System").length).toBeGreaterThan(0)
    expect(screen.queryAllByText("Product Data").length).toBeGreaterThan(0)
  })

  it("renders the Overview link above the grouped sections", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, { initialEntries: ["/admin"] })

    await screen.findAllByText("Operations")
    const overviewLinks = screen.getAllByRole("link", { name: "Overview" })
    expect(overviewLinks.length).toBeGreaterThanOrEqual(1)
  })

  it("places plugin pages with a known group_id into the matching section", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(
          jsonResponse({
            pages: [
              {
                id: "test.perf",
                label: "Performance",
                label_key: null,
                path: "/admin/performance",
                paths: ["/admin/performance"],
                order: 10,
                group_id: "observability"
              }
            ]
          })
        )
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, { initialEntries: ["/admin"] })

    await screen.findByText("Performance")
    expect(screen.getByRole("link", { name: "Performance" })).toBeInTheDocument()
  })

  it("shows Features in System group when feature flags exist", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }
      if (String(input).includes("/api/v1/app/terminal_sessions")) {
        return Promise.resolve(jsonResponse({ sessions: [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, {
      initialEntries: ["/admin"],
      bootstrap: bootstrapPayload({ feature_flags: { terminal: true } })
    })

    await screen.findAllByText("System")
    expect(screen.getAllByRole("link", { name: "Features" })).not.toHaveLength(0)
  })

  it("omits Features from the nav when no feature flags are configured", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, {
      initialEntries: ["/admin"],
      bootstrap: bootstrapPayload({ feature_flags: {} })
    })

    await screen.findAllByText("System")
    expect(screen.queryByRole("link", { name: "Features" })).not.toBeInTheDocument()
  })

  it("opens a nested conditional control from an Admin link after its rule loads", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input).endsWith("/plugin_pages")) return jsonResponse({ pages: [], settings: searchMetadata })
      if (String(input).endsWith("/runtime_image_build_network_rules"))
        return jsonResponse({
          source_classes: searchMetadata.sources,
          rules: [{ id: 42, source_class: "internal_mirror", enabled: true, host: "example.org", port: 443, required: false, ecosystem: "npm" }]
        })
      return jsonResponse({})
    })
    renderAppChrome(<EnvironmentNetworkRules />, { initialEntries: ["/app-shell/admin/environment_policy/network_rules#network-42-required_mirror"] })
    const mirror = await screen.findByRole("checkbox", { name: "Required mirror" })
    await waitFor(() => expect(mirror.closest("label")).toHaveFocus())
    expect(mirror).not.toBeChecked()
    expect(screen.getByDisplayValue("example.org")).toBeVisible()
  })

  it("restores the destination accordion and selects a contributed field on mobile", async () => {
    const page = {
      id: "sample.page",
      label: "Samples",
      path: "/admin/sample",
      paths: ["/admin/sample", "/admin/sample/:id/edit"],
      group_id: "system",
      order: 1,
      settings: [{ id: "sample-size", label: "Sample size", path: "/admin/sample/3/edit" }]
    }
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ pages: [page] }))
    renderAppChrome(
      <label data-setting="sample-size">
        Size
        <input defaultValue="7" />
      </label>,
      { initialEntries: ["/admin"] }
    )
    const desktop = await screen.findByRole("navigation", { name: "Admin" })
    const mobile = screen.getAllByRole("combobox", { name: "Search admin pages and settings" }).find((input) => !desktop.contains(input))!
    fireEvent.change(mobile, { target: { value: "sample size" } })
    const result = await screen.findByRole("option", { name: /Sample size.*Samples/ })
    expect(result).toHaveAttribute("href", "/admin/sample/3/edit#sample-size")
    fireEvent.click(result)
    await waitFor(() => expect(screen.getByLabelText("Size").closest("label")).toHaveFocus())
    expect(screen.getByRole("button", { name: "System" })).toHaveAttribute("aria-expanded", "true")
    expect(mobile).toHaveValue("")
  })

  it("withholds the search and ignores field links without Admin access", async () => {
    const base = bootstrapPayload()
    renderAppChrome(<section data-setting="console-permissions">Example panel</section>, {
      initialEntries: ["/admin/console#console-permissions"],
      bootstrap: { ...base, current_user: { ...base.current_user!, admin: false } }
    })
    expect(await screen.findByText("Example panel")).not.toHaveFocus()
    expect(screen.queryByRole("combobox", { name: "Search admin pages and settings" })).toBeNull()
  })

  it("ignores a plugin field link when its frontend contribution is unavailable", async () => {
    const page = {
      id: "gone.page",
      component: "gone/Missing",
      label: "Missing page",
      path: "/admin/gone",
      paths: ["/admin/gone"],
      order: 1,
      settings: [{ id: "gone-row", label: "Missing field" }]
    }
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ pages: [page] }))
    renderAppChrome(<section data-setting="gone-row">Example panel</section>, { initialEntries: ["/admin/gone#gone-row"] })
    const navigation = await screen.findByRole("navigation", { name: "Admin" })
    await within(navigation).findByRole("link", { name: "Missing page" })
    fireEvent.change(within(navigation).getByRole("combobox"), { target: { value: "Missing field" } })
    expect(screen.queryByRole("option")).toBeNull()
    expect(screen.getByText("Example panel")).not.toHaveFocus()
  })

  it("ignores direct links for unavailable contributions and hidden feature controls", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ pages: [], settings: searchMetadata }))
    renderAppChrome(<article data-setting="feature-sample">Hidden</article>, {
      initialEntries: ["/admin/features#feature-sample"],
      bootstrap: bootstrapPayload({ feature_flags: {} })
    })
    const desktop = await screen.findByRole("navigation", { name: "Admin" })
    fireEvent.change(within(desktop).getByRole("combobox"), { target: { value: "Worker limit" } })
    expect(await screen.findByRole("option", { name: /Worker limit/ })).toHaveAttribute("href", "/admin/plugins/example#plugin-setting-example-limit")
    expect(screen.getByText("Hidden")).not.toHaveFocus()
    fireEvent.change(within(desktop).getByRole("combobox"), { target: { value: "Sample flag" } })
    expect(screen.queryByRole("option")).toBeNull()
  })

  it("floats ranked page and setting results outside the desktop scroll container", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [], settings: searchMetadata }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, { initialEntries: ["/admin"] })

    const navigation = await screen.findByRole("navigation", { name: "Admin" })
    fireEvent.change(within(navigation).getByRole("combobox", { name: "Search admin pages and settings" }), { target: { value: "retention" } })

    const results = screen.getByRole("listbox")
    expect(navigation).not.toContainElement(results)
    expect(within(navigation).getByRole("link", { name: "Queue" })).toBeInTheDocument()
    const page = within(results).getByRole("option", { name: /Retention Settings Page/i })
    expect(page).toHaveAttribute("aria-selected", "true")
    expect(page).toHaveAttribute("href", "/admin/retention_settings")
    expect(await within(results).findByRole("option", { name: /Retention window for notifications/ })).toHaveAttribute(
      "href",
      "/admin/retention_settings#retention-value-notification"
    )
    expect(within(results).getByRole("option", { name: /Infinite retention · job_logs/ })).toHaveAttribute(
      "href",
      "/admin/retention_settings#retention-infinite-log"
    )
    const input = within(navigation).getByRole("combobox")
    fireEvent.keyDown(input, { key: "ArrowDown" })
    expect(input).toHaveAttribute("aria-activedescendant", within(results).getAllByRole("option")[1].id)
    const setting = within(results).getByRole("option", { name: /Walkthrough video retention/i })
    expect(setting).toHaveAttribute("href", "/settings/edit#admin-settings-video-retention")
    fireEvent.keyDown(input, { key: "Escape" })
    expect(input).toHaveValue("")
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })

  it("shows no-results feedback when admin navigation search has no page matches", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, { initialEntries: ["/admin"] })

    const navigation = await screen.findByRole("navigation", { name: "Admin" })
    fireEvent.change(within(navigation).getByRole("combobox", { name: "Search admin pages and settings" }), { target: { value: "definitely absent" } })

    expect(screen.getByRole("status")).toHaveTextContent("No matches. Try a page or setting name.")
    fireEvent.pointerDown(document.body)
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument()
  })

  it("replaces mobile links inline and restores the expanded group on clear", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ pages: [] }))
    renderAppChrome(<div />, { initialEntries: ["/admin"] })
    const desktop = await screen.findByRole("navigation", { name: "Admin" })
    const mobile = screen.getAllByRole("combobox", { name: "Search admin pages and settings" }).find((input) => !desktop.contains(input))!
    fireEvent.click(screen.getByRole("button", { name: "System" }))
    fireEvent.change(mobile, { target: { value: "recording expiry" } })
    expect(screen.queryByRole("button", { name: "System" })).not.toBeInTheDocument()
    expect(screen.getByRole("option", { name: /Walkthrough video retention.*recording expiry/ })).toBeVisible()
    fireEvent.click(screen.getByRole("button", { name: "Clear" }))
    expect(screen.getByRole("button", { name: "System" })).toHaveAttribute("aria-expanded", "true")
    expect(mobile).toHaveFocus()
  })

  it("uses unique input ids for the desktop and mobile admin navigation searches", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      if (String(input) === "/api/v1/app/admin/plugin_pages") {
        return Promise.resolve(jsonResponse({ pages: [] }))
      }
      return Promise.resolve(jsonResponse({}))
    })

    renderAppChrome(<div />, { initialEntries: ["/admin"] })

    const searchInputs = await screen.findAllByRole("combobox", { name: "Search admin pages and settings" })
    const navigation = screen.getByRole("navigation", { name: "Admin" })
    expect(within(navigation).getByRole("combobox", { name: "Search admin pages and settings" })).toBeInTheDocument()
    expect(searchInputs.some((input) => !navigation.contains(input))).toBe(true)
    for (const input of searchInputs) expect(input.id).not.toBe("")
    expect(new Set(searchInputs.map((input) => input.id)).size).toBe(searchInputs.length)
  })

  it("does not render the admin nav on non-admin paths", () => {
    renderAppChrome(<div />, { initialEntries: ["/repositories"] })

    expect(screen.queryByText("Operations")).not.toBeInTheDocument()
    expect(screen.queryByText("Observability")).not.toBeInTheDocument()
  })
})

describe("buildAdminNavItems", () => {
  const translate = (key: string, options?: { defaultValue?: string }) => options?.defaultValue ?? key

  it("returns overview item as standalone and groups rest by group id", () => {
    const { overviewItem, groups } = buildAdminNavItems({}, [], translate)

    expect(overviewItem?.id).toBe("overview")
    const operationsGroup = groups.find(({ group }) => group.id === "operations")
    expect(operationsGroup).toBeDefined()
    expect(operationsGroup?.items.map((i) => i.id)).toContain("queue")
    expect(operationsGroup?.items.map((i) => i.id)).toContain("stuck")
  })

  it("excludes Features when feature flags object is empty", () => {
    const { groups } = buildAdminNavItems({}, [], translate)
    const systemGroup = groups.find(({ group }) => group.id === "system")
    expect(systemGroup?.items.map((i) => i.id)).not.toContain("features")
  })

  it("includes Features in system group when feature flags are present", () => {
    const { groups } = buildAdminNavItems({ terminal: true }, [], translate)
    const systemGroup = groups.find(({ group }) => group.id === "system")
    expect(systemGroup?.items.map((i) => i.id)).toContain("features")
  })

  it("places plugin pages with known group_id into the correct group", () => {
    const { groups } = buildAdminNavItems(
      {},
      [
        {
          id: "test.logs",
          label: "Logs",
          path: "/admin/logs",
          paths: ["/admin/logs"],
          order: 50,
          group_id: "observability"
        }
      ],
      translate
    )

    const observabilityGroup = groups.find(({ group }) => group.id === "observability")
    expect(observabilityGroup?.items.map((i) => i.id)).toContain("test.logs")
  })

  it("puts plugin pages with unknown group_id in ungroupedExtensions", () => {
    const { ungroupedExtensions } = buildAdminNavItems(
      {},
      [
        {
          id: "test.custom",
          label: "Custom Page",
          path: "/admin/custom",
          paths: ["/admin/custom"],
          order: 10,
          group_id: "unknown_group"
        }
      ],
      translate
    )

    expect(ungroupedExtensions.map((i) => i.id)).toContain("test.custom")
  })

  it("puts plugin pages without group_id in ungroupedExtensions", () => {
    const { ungroupedExtensions } = buildAdminNavItems(
      {},
      [
        {
          id: "test.legacy",
          label: "Legacy",
          path: "/admin/legacy",
          paths: ["/admin/legacy"],
          order: 10
        }
      ],
      translate
    )

    expect(ungroupedExtensions.map((i) => i.id)).toContain("test.legacy")
  })

  it("does not duplicate a plugin's admin page nav entry (agent_insights)", () => {
    const { groups } = buildAdminNavItems(
      {},
      [
        {
          id: "agent_insights.admin",
          label: "Insights",
          label_key: "agent_insights:nav_insights",
          path: "/admin/insights",
          paths: ["/admin/insights"],
          order: 20,
          group_id: "product_data"
        }
      ],
      translate
    )

    const productDataGroup = groups.find(({ group }) => group.id === "product_data")
    const insightsItems = productDataGroup?.items.filter((i) => i.label === "Insights") ?? []
    expect(insightsItems).toHaveLength(1)
  })

  it("sorts group items by order then label", () => {
    const { groups } = buildAdminNavItems(
      {},
      [
        { id: "p.b", label: "B Plugin", path: "/admin/b", paths: ["/admin/b"], order: 10, group_id: "operations" },
        { id: "p.a", label: "A Plugin", path: "/admin/a", paths: ["/admin/a"], order: 10, group_id: "operations" }
      ],
      translate
    )

    const opItems = groups.find(({ group }) => group.id === "operations")?.items.map((i) => i.id) ?? []
    const aIndex = opItems.indexOf("p.a")
    const bIndex = opItems.indexOf("p.b")
    expect(aIndex).toBeGreaterThanOrEqual(0)
    expect(aIndex).toBeLessThan(bIndex)
  })

  it("orders operations by triage, execution internals, then event logs", () => {
    const { groups } = buildAdminNavItems({}, [], translate)
    const opItems = groups.find(({ group }) => group.id === "operations")?.items.map((i) => i.id) ?? []

    const ordered = ["queue", "stuck", "work_units", "maintenance_tasks", "processes", "runtime_images", "activity", "reconciler_activity"]
    expect(opItems.filter((id) => ordered.includes(id))).toEqual(ordered)
  })

  it("preserves stable group ids in order", () => {
    const stable = ["operations", "observability", "users_access", "system", "product_data"]
    const ids = ADMIN_NAV_GROUPS.map((group) => group.id)
    expect(ids.filter((id) => stable.includes(id))).toEqual(stable)
    expect(new Set(ids).size).toBe(ids.length)
  })

  it("includes scoped_chat_events in the product_data group", () => {
    const scopedChatEvents = CORE_ADMIN_NAV_ITEMS.find((i) => i.id === "scoped_chat_events")
    expect(scopedChatEvents).toBeDefined()
    expect(scopedChatEvents?.groupId).toBe("product_data")
  })

  it("does not duplicate a plugin-owned insights nav entry", () => {
    expect(CORE_ADMIN_NAV_ITEMS.find((i) => i.id === "insights")).toBeUndefined()
  })
})

describe("adminSearchPages", () => {
  const translate = (key: string, options?: { defaultValue?: string }) => options?.defaultValue ?? key

  it("keeps every visible page and gives each setting a unique destination", () => {
    const pages = adminSearchPages(buildAdminNavItems({ sample: true }, [], translate), translate, searchMetadata)
    for (const item of CORE_ADMIN_NAV_ITEMS) expect(pages).toContainEqual(expect.objectContaining({ id: item.id, to: item.to }))
    const targets = pages.flatMap((page) => (page.fields ?? []).map((field) => (field.to ?? page.to) + "#" + field.id))
    expect(new Set(targets).size).toBe(targets.length)
    const controls: Record<string, string[]> = {
      "/admin/users/4": ["user-aria_role-4", "user-scheduling-4"],
      "/admin/teams": ["team-create"],
      "/admin/teams/2": ["team-name-2", "team-email-2", "team-role-2", "membership-3", "membership-8"],
      "/admin/console": ["console-polling", "console-runs", "console-permissions"],
      "/admin/work_units": ["work-unit-debug"],
      "/invitations": ["invitation-email"],
      "/admin/plugins": ["registry-name", "registry-url", "registry-7"],
      "/admin/plugins/example": ["plugin-toggle-example", "plugin-setting-example-limit"],
      "/admin/features": ["feature-sample"],
      "/admin/environment_policy": ["policy-cpus", "policy-severity-critical"],
      "/admin/retention_settings": [
        "retention-available-space-override",
        "retention-rollback",
        "retention-launch-failure",
        "retention-value-notification",
        "retention-infinite-notification",
        "retention-value-log",
        "retention-infinite-log",
        "retention-archive-log"
      ]
    }
    const shared = ["source_class", "host", "port", "note", "enabled"]
    const mirror = [...shared, "ecosystem", "required_mirror"]
    controls["/admin/environment_policy/network_rules"] = [
      "network-rules",
      ...shared.map((key) => "network-new-source_host-" + key),
      ...mirror.map((key) => "network-new-internal_mirror-" + key),
      ...mirror.map((key) => "network-42-" + key)
    ]
    for (const [path, ids] of Object.entries(controls)) {
      expect(targets.filter((url) => url.startsWith(path + "#")).sort()).toEqual(ids.map((id) => path + "#" + id).sort())
    }
    expect(targets).toContain("/admin/retention_settings#retention-archive-log")
    expect(targets).not.toContain("/admin/retention_settings#retention-archive-notification")
    expect(targets).not.toContain("/admin/environment_policy/network_rules#network-new-source_host-required_mirror")
    expect(pages.find((page) => page.id === "queue")?.fields ?? []).toEqual([])
  })

  it("searches plugin and core labels and excludes hidden pages", () => {
    const navItems = buildAdminNavItems(
      {},
      [
        {
          id: "test.retention_report",
          label: "Retention Report",
          search_only: true,
          path: "/admin/retention_report",
          paths: ["/admin/retention_report"],
          order: 5,
          group_id: "observability"
        }
      ],
      translate
    )

    const menu = [...navItems.groups.flatMap((group) => group.items), ...navItems.ungroupedExtensions]
    expect(menu.some((item) => item.id === "test.retention_report")).toBe(false)
    const pages = adminSearchPages(navItems, translate)
    const labels = searchSettings(pages, "admin", "retention").map((hit) => hit.label)
    expect(labels).toContain("Retention Report")
    expect(labels).toContain("nav_retention_settings")
    expect(searchSettings(pages, "admin", "nav_features")).toEqual([])
    expect(searchSettings(pages, "admin", "operations")).toEqual([])
    expect(searchSettings(pages, "admin", "/admin/")).toEqual([])
    expect(searchSettings(pages, "user", "retention")).toEqual([])
  })

  it("orders exact, prefix, substring and alias matches across pages and fields", () => {
    const results = searchSettings(
      [
        {
          scope: "admin",
          id: "a",
          label: "Old video",
          to: "/a",
          fields: [
            { id: "quota", label: "Quota", aliases: ["Video storage"] },
            { id: "video", label: "Video" }
          ]
        },
        { scope: "admin", id: "b", label: "Video settings", to: "/b" }
      ],
      "admin",
      " VIDEO "
    )
    expect(results.map((hit) => hit.id)).toEqual(["video", "b", "a", "quota"])
  })
})

describe("chatSectionsFromPayload", () => {
  it("deduplicates loaded chats that overlap with main query groups", () => {
    const sections = chatSectionsFromPayload(
      [
        chatGroup({
          key: "general",
          chats: [
            chatNav({ id: 2, title: "Main query overlap", last_message_at: "2026-06-27T12:01:00Z" }),
            chatNav({ id: 1, title: "Main only", last_message_at: "2026-06-27T12:00:00Z" })
          ],
          has_more: true
        })
      ],
      {
        general: {
          chats: [
            chatNav({ id: 2, title: "Main query overlap", last_message_at: "2026-06-27T12:01:00Z" }),
            chatNav({ id: 3, title: "Loaded only", last_message_at: "2026-06-27T12:02:00Z" })
          ],
          has_more: false
        }
      }
    )

    expect(sections[0].chats.map((chat) => chat.id)).toEqual([2, 1, 3])
    expect(sections[0].chats.filter((chat) => chat.id === 2)).toHaveLength(1)
    expect(sections[0].has_more).toBe(false)
  })

  describe("keyboard shortcuts help", () => {
    it("opens the shortcuts help modal on '?' and lists the shortcut itself", () => {
      renderAppChrome()

      expect(screen.queryByRole("dialog", { name: "Keyboard shortcuts" })).not.toBeInTheDocument()

      fireEvent.keyDown(window, { key: "?" })

      const dialog = screen.getByRole("dialog", { name: "Keyboard shortcuts" })
      expect(within(dialog).getByText("Show keyboard shortcuts")).toBeInTheDocument()
      expect(within(dialog).getByText("Report a bug")).toBeInTheDocument()
      expect(within(dialog).getByText(/^(⌘|Ctrl) \+ B$/)).toBeInTheDocument()
      expect(within(dialog).getByText("Global")).toBeInTheDocument()
    })

    it("lists Go to… once under Global and leaves G alone until help closes", () => {
      renderAppChrome()
      fireEvent.keyDown(window, { key: "?" })
      const help = screen.getByRole("dialog", { name: "Keyboard shortcuts" })
      const group = within(help).getByRole("heading", { name: "Global" }).parentElement!
      const label = within(help).getByText("Go to…")
      expect(group).toContainElement(label)
      expect(within(group).getByText("Show keyboard shortcuts")).toBeVisible()
      expect(within(group).getByText("Report a bug")).toBeVisible()
      expect(label.closest("li")).toContainElement(within(help).getByText("G", { selector: "kbd" }))

      expect(fireEvent.keyDown(document.body, { key: "g" })).toBe(true)
      expect(screen.queryByRole("dialog", { name: "Go to" })).toBeNull()
      fireEvent.keyDown(window, { key: "Escape" })
      expect(help).not.toBeInTheDocument()
      fireEvent.keyDown(document.body, { key: "g" })
      expect(screen.getByRole("dialog", { name: "Go to" })).toBeVisible()
    })

    it("leaves protected G events to the focused surface", () => {
      renderAppChrome(
        <div>
          <div className="xterm">Terminal surface</div>
          <div className="cm-editor">Editor surface</div>
          <div data-goto-shortcut="off">Opted out</div>
          <button onKeyDown={(event) => event.preventDefault()}>Handles G</button>
        </div>
      )
      for (const text of ["Terminal surface", "Editor surface", "Opted out"]) {
        expect(fireEvent.keyDown(screen.getByText(text), { key: "g" })).toBe(true)
      }
      for (const flags of [{ repeat: true }, { isComposing: true }, { keyCode: 229 }, { ctrlKey: true }]) {
        expect(fireEvent.keyDown(document.body, { key: "g", ...flags })).toBe(true)
      }
      fireEvent.keyDown(screen.getByText("Handles G"), { key: "g" })
      expect(screen.queryByRole("dialog", { name: "Go to" })).toBeNull()
    })

    it("does not open the shortcuts help modal while typing in an input", () => {
      renderAppChrome()

      fireEvent.keyDown(screen.getByLabelText("Search Syrus"), { key: "?" })

      expect(screen.queryByRole("dialog", { name: "Keyboard shortcuts" })).not.toBeInTheDocument()
    })

    it("closes the shortcuts help modal from its close button", () => {
      renderAppChrome()

      fireEvent.keyDown(window, { key: "?" })
      const dialog = screen.getByRole("dialog", { name: "Keyboard shortcuts" })

      fireEvent.click(within(dialog).getByRole("button", { name: "Close keyboard shortcuts" }))

      expect(screen.queryByRole("dialog", { name: "Keyboard shortcuts" })).not.toBeInTheDocument()
    })
  })
})

describe("AppChromeV2 signed-out chrome", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  // The chrome renders on the sign-in page, where this endpoint 401s -- and the
  // 401 handler navigates to the sign-in page, which remounts the chrome. Left
  // ungated the pair spins: a logged-out tab held ~26 requests/second.
  it("does not request the maintenance sidebar when nobody is signed in", async () => {
    const requests = mockMaintenanceSidebar([])
    const shortcut = vi.fn()

    renderAppChrome(<SignedOutShortcutProbe onShortcut={shortcut} />, {
      bootstrap: signedOutBootstrap(),
      initialEntries: ["/session/new"]
    })

    await waitFor(() => expect(screen.getByText("Sign in")).toBeInTheDocument())
    expect(requests).not.toHaveBeenCalledWith("/api/v1/app/maintenance_tasks/sidebar", expect.anything())
    expect(screen.queryByTestId("desktop-sidebar")).not.toBeInTheDocument()
    expect(screen.queryByRole("dialog", { name: "Keyboard shortcuts" })).not.toBeInTheDocument()
    fireEvent.keyDown(window, { key: "k" })
    expect(shortcut).not.toHaveBeenCalled()
  })

  it("requests it once somebody is signed in", async () => {
    mockMaintenanceSidebar([maintenanceTask()])

    renderAppChrome(<div>Dashboard</div>, { initialEntries: ["/dashboard"] })

    expect(await screen.findByText("Repair stale indexes")).toBeInTheDocument()
  })
})

describe("AppChromeV2 maintenance sidebar", () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("remembers the collapsed maintenance task state across remounts", async () => {
    mockMaintenanceSidebar([maintenanceTask()])

    const firstRender = renderAppChrome()
    await screen.findByText("Repair stale indexes")

    fireEvent.click(screen.getByRole("button", { name: "Maintenance" }))

    expect(screen.queryByText("Repair stale indexes")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: /1 maintenance task/i })).toBeInTheDocument()

    firstRender.unmount()
    renderAppChrome()

    expect(await screen.findByRole("button", { name: /1 maintenance task/i })).toBeInTheDocument()
    expect(screen.queryByText("Repair stale indexes")).not.toBeInTheDocument()
  })

  it("expands a remembered collapsed maintenance box when a new task appears", async () => {
    window.localStorage.setItem(
      "syrus.maintenance_sidebar.state",
      JSON.stringify({
        collapsed: true,
        taskKeys: ["1:repair-stale-indexes"]
      })
    )
    mockMaintenanceSidebar([
      maintenanceTask({ id: 1, task_key: "repair-stale-indexes", title: "Repair stale indexes" }),
      maintenanceTask({ id: 2, task_key: "backfill-agents", title: "Backfill agents" })
    ])

    renderAppChrome()

    await screen.findByText("Repair stale indexes")
    expect(screen.getByText("Backfill agents")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /2 maintenance tasks/i })).not.toBeInTheDocument()
  })

  it("shows sidebar action failures", async () => {
    mockMaintenanceSidebar([maintenanceTask()])

    renderAppChrome()
    fireEvent.click(await screen.findByRole("button", { name: "Start task" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("The maintenance task action failed.")
  })

  it("handles documentation loading failures without an unhandled rejection", async () => {
    mockMaintenanceSidebar([maintenanceTask()])

    renderAppChrome()
    fireEvent.click(await screen.findByRole("button", { name: "Open documentation" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Maintenance task could not be loaded.")
  })
})

function signedOutBootstrap(): BootstrapPayload {
  return { ...bootstrapPayload(), current_user: null }
}

function MobileChatHeaderTestDriver() {
  const mobileHeader = useMobileChatHeaderControls()
  const lastScrollTopRef = useRef(0)

  return (
    <div
      data-testid="chat-message-stream"
      onClick={() => mobileHeader.revealHeader()}
      onScroll={(event) => {
        const current = event.currentTarget.scrollTop
        mobileHeader.reportScrollDelta(current - lastScrollTopRef.current)
        lastScrollTopRef.current = current
      }}
    >
      Chat body
    </div>
  )
}

function renderAppChrome(
  ui: ReactElement = <div>Dashboard</div>,
  options: {
    initialEntries?: string[]
    queryClient?: QueryClient
    routeWrapper?: boolean
    bootstrap?: BootstrapPayload
  } = {}
) {
  const queryClient = options.queryClient ?? new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const chrome = <AppChromeV2 initialBootstrap={options.bootstrap ?? bootstrapPayload()}>{ui}</AppChromeV2>

  return render(
    <QueryClientProvider client={queryClient}>
      {/* A neutral route that doesn't match any primary nav item (unlike
          "/repositories", now that it has its own smart-folder subnav) --
          otherwise every test using the default route would need to mock
          that subnav's smart-folder fetch too. */}
      <MemoryRouter initialEntries={options.initialEntries ?? ["/settings"]}>
        {options.routeWrapper ? (
          <Routes>
            <Route element={chrome} path="*" />
          </Routes>
        ) : (
          chrome
        )}
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function LocationProbe() {
  const location = useLocation()
  return (
    <div data-testid="location">
      {location.pathname}
      {location.search}
    </div>
  )
}

function SignedOutShortcutProbe({ onShortcut }: { onShortcut: () => void }) {
  useShortcut("k", onShortcut, { description: "Signed-out probe", group: "Test" })
  return <div>Sign in</div>
}

function chatNav(overrides: Partial<ChatNavRecord> = {}): ChatNavRecord {
  return {
    id: 1,
    title: "Chat",
    title_pending: false,
    pinned: false,
    chat_path: `/chats/${overrides.id ?? 1}`,
    repository: null,
    pending_proposal_count: 0,
    scratchpad_items_count: 0,
    current: false,
    last_message_at: "2026-06-27T12:00:00Z",
    unread: false,
    created_at: "2026-06-27T12:00:00Z",
    updated_at: "2026-06-27T12:00:00Z",
    ...overrides
  }
}

function chatGroup(overrides: Partial<ChatGroupRecord> = {}): ChatGroupRecord {
  return {
    key: "general",
    label: "General",
    repository_id: null,
    chats: [],
    has_more: false,
    ...overrides
  }
}

function chatsIndexPayload(overrides: Partial<ChatsIndexPayload> = {}): ChatsIndexPayload {
  return {
    groups: [],
    repositories: [],
    ...overrides
  }
}

function moreChatsPayload(overrides: Partial<MoreChatsPayload> = {}): MoreChatsPayload {
  return {
    chats: [],
    has_more: false,
    ...overrides
  }
}

function mockMaintenanceSidebar(tasks: MaintenanceTask[]) {
  return vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const path = new URL(String(input), window.location.origin).pathname
    if (path === "/api/v1/app/maintenance_tasks/sidebar") return jsonResponse({ tasks })
    if (path === "/api/v1/app/admin/maintenance_tasks/1/start" && init?.method === "POST") {
      throw new TypeError("Network unavailable")
    }
    if (path === "/api/v1/app/admin/maintenance_tasks/1") throw new TypeError("Network unavailable")
    if (path === "/api/v1/app/dashboard") return jsonResponse(dashboardChromePayload({ subject: "job" }))
    if (path === "/api/v1/app/chats") return jsonResponse(chatsIndexPayload())
    return jsonResponse({}, 404)
  })
}

function maintenanceTask(overrides: Partial<MaintenanceTask> = {}): MaintenanceTask {
  return {
    id: 1,
    definition_key: "repair_stale_indexes",
    task_key: "repair-stale-indexes",
    state: "pending",
    recurrence: "one_off",
    category: "data",
    title: "Repair stale indexes",
    summary: "Repair stale search indexes.",
    trigger_kind: "manual",
    trigger_key: "repair_stale_indexes",
    required_role: "admin",
    current_step_key: null,
    current_step_title: null,
    total_units: 10,
    completed_units: 0,
    failed_units: 0,
    progress_percent: 0,
    eta_seconds: null,
    started_at: null,
    finished_at: null,
    paused_at: null,
    cancelled_at: null,
    dismissed_at: null,
    last_error: null,
    pending_reason: null,
    documentation: null,
    steps: [],
    paths: { admin: "/admin/maintenance_tasks/1", api: "/api/v1/app/admin/maintenance_tasks/1" },
    ...overrides
  }
}

function dashboardChromePayload(overrides: { subject: "job" | "epic" | "workflow" }) {
  return {
    subject: overrides.subject,
    view: "list",
    page: 1,
    per_page: 25,
    counts: { jobs: 1, epics: 0, workflows: 0 },
    preferences: {
      sort: { column: "created_at", direction: "desc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "team",
      owner_user_id: null,
      owner_id: null
    },
    controls: {
      views: ["list"],
      ownership_scopes: [],
      owners: [],
      sort_columns: [],
      sort_directions: [],
      columns: { required: [], optional: [] },
      kanban_lanes: [],
      filter_schema: [],
      filter_suggestions: []
    },
    filter: null,
    landing_queue: { visible: false, paused: false, toggle_path: "/api/v1/app/dashboard/landing_pause" },
    ownership_scope: { scope: "team", owner_user_id: null, owner_user: null },
    ownership: { scope: "team", owner_id: null, team_user_count: 1, badges_visible: false },
    smart_folders: [],
    active_smart_folder_id: null,
    setup: null,
    paths: {
      dashboard_path: "/dashboard",
      dashboard_jobs_path: "/dashboard/jobs",
      dashboard_epics_path: "/dashboard/epics",
      dashboard_workflows_path: "/dashboard/workflows",
      new_epic_path: "/epics/new",
      new_job_path: "/jobs/new",
      app_dashboard_path: "/api/v1/app/dashboard"
    }
  }
}

function bootstrapPayload(overrides: Partial<BootstrapPayload> = {}): BootstrapPayload {
  return {
    current_user: {
      id: 1,
      email_address: "operator@example.com",
      name: "Operator",
      first_name: null,
      last_name: null,
      display_name: "Operator",
      admin: true,
      scheduling_paused: false,
      landing_paused: false,
      agent_provider: "claude",
      agent_max_turns: 200,
      theme: "light"
    },
    team_user_count: 1,
    app: { revision: "dev", revision_url: null },
    public: {
      first_signup: false,
      signups_open: false,
      signup_path: "/users/new",
      sign_in_path: "/session/new",
      docs_url: "https://syrus.dev/docs/getting-started",
      evaluation_url: "https://syrus.dev/docs/deployment/docker-compose"
    },
    navigation: { default_chat_path: "/dashboard" },
    setup: {
      complete: true,
      chat_started: true,
      next_step: "complete",
      progress: {
        completed: 4,
        total: 4,
        steps: []
      }
    },
    setup_status: null,
    csrf_token: "csrf-token",
    unread_notifications_count: 0,
    feature_flags: {},
    ...overrides
  } as unknown as BootstrapPayload
}

function oceanColorTheme() {
  return {
    id: 2,
    slug: "ocean",
    name: "Ocean",
    built_in: true,
    position: null,
    tokens: {
      light: { brand: "#1d6fa5" },
      dark: { brand: "#4db3e8" }
    }
  }
}

function forestColorTheme() {
  return {
    id: 3,
    slug: "forest",
    name: "Forest",
    built_in: true,
    position: null,
    tokens: {
      light: { brand: "#2f7d46" },
      dark: { brand: "#5fbf7d" }
    }
  }
}

function mockMatchMedia(coarsePointer: boolean) {
  const original = Object.getOwnPropertyDescriptor(window, "matchMedia")

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches: coarsePointer ? query === "(pointer: coarse)" : query !== "(pointer: coarse)",
      addEventListener: vi.fn(),
      removeEventListener: vi.fn()
    }))
  })

  return () => {
    if (original) {
      Object.defineProperty(window, "matchMedia", original)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  }
}

function mockColorSchemeMatchMedia(prefersDark: boolean) {
  const original = Object.getOwnPropertyDescriptor(window, "matchMedia")

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    // Keeps the desktop sidebar layout (matches: true for the "(min-width:
    // 1024px)" query the sidebar's own useMediaQuery hook checks) so this
    // only exercises prefers-color-scheme, not viewport-driven layout.
    value: vi.fn().mockImplementation((query: string) => ({
      matches: query === "(prefers-color-scheme: dark)" ? prefersDark : true,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn()
    }))
  })

  return () => {
    if (original) {
      Object.defineProperty(window, "matchMedia", original)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  }
}

function mockNarrowViewport() {
  const original = Object.getOwnPropertyDescriptor(window, "matchMedia")

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches: query !== "(min-width: 1024px)",
      addEventListener: vi.fn(),
      removeEventListener: vi.fn()
    }))
  })

  return () => {
    if (original) {
      Object.defineProperty(window, "matchMedia", original)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  }
}

function mockResponsiveViewport(initialDesktop: boolean) {
  const original = Object.getOwnPropertyDescriptor(window, "matchMedia")
  let desktop = initialDesktop
  const listeners = new Set<(event: MediaQueryListEvent) => void>()

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      get matches() {
        return query === "(min-width: 1024px)" ? desktop : false
      },
      addEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => listeners.add(listener),
      removeEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => listeners.delete(listener)
    }))
  })

  return {
    setDesktop(value: boolean) {
      desktop = value
      listeners.forEach((listener) => listener({ matches: desktop } as MediaQueryListEvent))
    },
    restore() {
      if (original) Object.defineProperty(window, "matchMedia", original)
      else Reflect.deleteProperty(window, "matchMedia")
    }
  }
}
