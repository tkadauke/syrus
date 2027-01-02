import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "./testSupport"
import type { AdminPluginPage } from "./api/adminPluginPages"
import { ThemeProvider } from "./contexts/ThemeContext"
import { PluginAdminPageRoute, pluginAdminComponentFor, pluginAdminComponentKeys, usePluginAdminPage } from "./pluginAdminPages"

beforeAll(async () => {
  await import("./builtInPluginContributions")
})
import i18n from "./i18n"

describe("plugin admin page registry", () => {
  it("discovers installed plugin admin route components by component key", () => {
    expect(pluginAdminComponentKeys()).toEqual(
      expect.arrayContaining([
        "admin_mysql/AdminMysql",
        "syrus_dev/AdminOperationalLogs",
        "syrus_dev/AdminPerformance",
        "syrus_dev/AdminPermissionModel",
        "syrus_dev/AdminDesignSystem",
        "syrus_dev/AdminSpaLoader"
      ])
    )
    expect(pluginAdminComponentFor("syrus_dev/AdminPerformance")).toBeTruthy()
    expect(pluginAdminComponentFor("syrus_dev/AdminPermissionModel")).toBeTruthy()
    expect(pluginAdminComponentFor("syrus_dev/AdminDesignSystem")).toBeTruthy()
    expect(pluginAdminComponentFor("syrus_dev/AdminSpaLoader")).toBeTruthy()
    expect(pluginAdminComponentFor("missing/Nope")).toBeNull()
  })
})

function servePages(pages: Array<Partial<AdminPluginPage> & { id: string; paths: string[] }>) {
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/api/v1/app/admin/plugin_pages")) {
      return jsonResponse({ pages: pages.map((page) => ({ label: page.id, path: page.paths[0], order: 0, ...page })) })
    }
    return jsonResponse({})
  })
}

describe("usePluginAdminPage", () => {
  afterEach(() => vi.restoreAllMocks())

  function Harness() {
    const { isPending, page } = usePluginAdminPage()
    if (isPending) return <p>pending</p>
    return <p>{page ? `matched:${page.id}` : "no match"}</p>
  }

  function renderAt(path: string, pages: Array<Partial<AdminPluginPage> & { id: string; paths: string[] }>) {
    servePages(pages)
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    return render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter initialEntries={[path]}>
          <Harness />
        </MemoryRouter>
      </QueryClientProvider>
    )
  }

  // Regression guard: this dispatcher used to compare paths with plain
  // string equality, unlike its sibling `usePluginSidebarPage`, so a
  // declared path carrying a route parameter could never match.
  it("matches a declared path carrying a route parameter", async () => {
    renderAt("/admin/widgets/42", [{ id: "widgets.detail", paths: ["/admin/widgets/:id"] }])

    expect(await screen.findByText("matched:widgets.detail")).toBeInTheDocument()
  })

  it("matches a plainly declared path with no parameters", async () => {
    renderAt("/admin/widgets", [{ id: "widgets.index", paths: ["/admin/widgets"] }])

    expect(await screen.findByText("matched:widgets.index")).toBeInTheDocument()
  })

  it.each([
    ["/admin/widgets/42/edit", "matched:widgets"],
    ["/admin/widgets/43/edit", "no match"]
  ])("resolves only contributed search-only editor routes at %s", async (path, expected) => {
    renderAt(path, [
      {
        id: "widgets",
        paths: ["/admin/widgets", "/admin/widgets/:id/edit"],
        search_only: true,
        settings: [{ id: "widget-42-size", label: "Size", path: "/admin/widgets/42/edit" }]
      }
    ])
    expect(await screen.findByText(expected)).toBeInTheDocument()
  })

  it("does not match an unrelated path", async () => {
    renderAt("/admin/other", [{ id: "widgets.index", paths: ["/admin/widgets"] }])

    expect(await screen.findByText("no match")).toBeInTheDocument()
  })
})

describe("PluginAdminPageRoute", () => {
  afterEach(() => vi.restoreAllMocks())

  function renderRoute(path: string, pages: Array<Partial<AdminPluginPage> & { id: string; paths: string[]; component: string }>) {
    servePages(pages)
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    return render(
      <QueryClientProvider client={queryClient}>
        <ThemeProvider theme="light">
          <MemoryRouter initialEntries={[path]}>
            <PluginAdminPageRoute />
          </MemoryRouter>
        </ThemeProvider>
      </QueryClientProvider>
    )
  }

  it("renders the matched plugin page's own heading for a plainly declared path", async () => {
    i18n.removeResourceBundle("en", "admin_mysql")
    renderRoute("/admin/mysql", [{ id: "admin_mysql.mysql", paths: ["/admin/mysql"], component: "admin_mysql/AdminMysql" }])

    expect(await screen.findByRole("heading", { level: 1, name: "MySQL" })).toBeInTheDocument()
    expect(i18n.hasResourceBundle("en", "admin_mysql")).toBe(true)
  })

  it("renders the matched plugin page's own heading for a path carrying a route parameter", async () => {
    renderRoute("/admin/insights/42", [{ id: "agent_insights.admin", paths: ["/admin/insights/:id"], component: "agent_insights/AdminInsights" }])

    expect(await screen.findByRole("heading", { level: 1, name: "Insights" })).toBeInTheDocument()
  })

  it("renders the syrus_dev design system gallery through the plugin admin route", async () => {
    renderRoute("/admin/design_system", [{ id: "syrus_dev.design_system", paths: ["/admin/design_system"], component: "syrus_dev/AdminDesignSystem" }])

    expect(await screen.findByRole("heading", { level: 1, name: "Design System" })).toBeInTheDocument()
    expect(screen.getByText("Semantic primitives")).toBeInTheDocument()
  })

  it("renders localized unavailable copy when no plugin admin page matches", async () => {
    renderRoute("/admin/mysql", [])

    expect(await screen.findByRole("heading", { level: 1, name: "Page unavailable" })).toBeInTheDocument()
    expect(screen.getByText("This admin page is not available right now.")).toBeInTheDocument()
    expect(screen.queryByText("plugin_pages.unavailable_heading")).not.toBeInTheDocument()
  })
})
