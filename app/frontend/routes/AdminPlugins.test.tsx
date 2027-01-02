import { latestJsonRequest } from "../../../spec/support/jsonRequest"
import { jsonResponse as buildJsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "../i18n"

const reloadMock = vi.hoisted(() => vi.fn())

vi.mock("../lib/pageReload", () => ({
  reloadPage: reloadMock
}))

import { AdminPluginDetail, AdminPlugins } from "./AdminPlugins"

function jsonResponse(body: unknown, status = 200) {
  const response = buildJsonResponse(body, status)
  response.json = async () => body
  return response
}

const pluginFilterSchema = [
  {
    field: "enabled",
    label: "Enabled",
    bucket: "enum",
    operators: ["is"],
    values: [
      { value: "enabled", label: "Enabled" },
      { value: "disabled", label: "Disabled" }
    ]
  },
  {
    field: "experimental",
    label: "Experimental",
    bucket: "enum",
    operators: ["is"],
    values: [
      { value: "experimental", label: "Experimental" },
      { value: "stable", label: "Stable" }
    ]
  },
  {
    field: "author",
    label: "Author",
    bucket: "string",
    operators: [
      "contains",
      "does_not_contain",
      "starts_with",
      "does_not_start_with",
      "ends_with",
      "does_not_end_with",
      "equals",
      "not_equals",
      "is_set",
      "is_unset"
    ],
    values: []
  },
  {
    field: "extension_point",
    label: "Extension point",
    bucket: "enum",
    operators: ["is", "is_not", "is_one_of", "is_none_of", "is_set", "is_unset"],
    values: [
      { value: "agent_provider", label: "Agent provider" },
      { value: "input_source", label: "Input source" }
    ]
  },
  {
    field: "category",
    label: "Category",
    bucket: "enum",
    operators: ["is", "is_not", "is_one_of", "is_none_of", "is_set", "is_unset"],
    values: [
      { value: "language", label: "Language & framework intelligence" },
      { value: "agent", label: "Agent provider" },
      { value: "input_source", label: "Input source" },
      { value: "mcp_tool_set", label: "MCP tool set" },
      { value: "platform_delivery", label: "Platform delivery" },
      { value: "connectivity", label: "Connectivity" },
      { value: "observability", label: "Observability" },
      { value: "tooling", label: "Tooling" }
    ]
  },
  {
    field: "search",
    label: "Search",
    bucket: "string",
    operators: ["contains"],
    values: [],
    free_text_search: true
  }
]

describe("AdminPlugins", () => {
  afterEach(async () => {
    i18n.removeResourceBundle("en", "localized_plugin")
    i18n.removeResourceBundle("de", "localized_plugin")
    await i18n.changeLanguage("en")
  })

  it("separates bundled, external, and convergence plugin workspaces into tabs", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [],
        convergence: { desired_revision: 1, divergence_threshold_seconds: 300, processes: [] }
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText("No plugins registered")).toBeVisible()
    expect(screen.getByLabelText("Plugin fleet convergence")).not.toBeVisible()
    expect(screen.getByLabelText("External plugin installer")).not.toBeVisible()

    fireEvent.click(screen.getByRole("button", { name: "External" }))
    expect(screen.getByLabelText("External plugin installer")).toBeVisible()
    expect(screen.getByText("No plugins registered")).not.toBeVisible()

    fireEvent.click(screen.getByRole("button", { name: "Convergence" }))
    expect(screen.getByLabelText("Plugin fleet convergence")).toBeVisible()
    expect(screen.getByLabelText("External plugin installer")).not.toBeVisible()
  })

  it("shows recovery state and clears one quarantined plugin", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        recovery: { safe_mode: null, quarantines: { weather: "changed since last good boot" }, locally_clearable: ["weather"] },
        plugins: [
          {
            name: "weather",
            display_name: "Weather",
            version: "1.0.0",
            trust_label: "verified",
            enabled: false,
            default_enabled: true,
            disableable: true,
            experimental: false,
            category: null,
            category_label: null,
            description: "Forecasts",
            homepage: null,
            icon_url: null,
            author: null,
            source: null,
            extension_points: [],
            disable_blockers: [],
            // The recovery action must follow the explicit ledger capability,
            // even if this process still has its pre-quarantine boot health.
            health: { state: "ok", reasons: [] },
            quarantine_clearable: true
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)
    expect(await screen.findByRole("alert")).toHaveTextContent("Plugin recovery mode is active")
    expect(screen.getByText("Verified")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Re-enable after restart" }))

    await waitFor(() =>
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/admin/plugins/weather/clear_quarantine", expect.objectContaining({ method: "POST" }))
    )
  })

  it("does not offer local recovery for fleet quarantine", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        recovery: { safe_mode: null, quarantines: { weather: "fleet quarantine" }, locally_clearable: [] },
        plugins: [
          {
            name: "weather",
            display_name: "Weather",
            version: "1.0.0",
            enabled: false,
            default_enabled: true,
            disableable: true,
            experimental: false,
            category: null,
            category_label: null,
            description: "Forecasts",
            homepage: null,
            icon_url: null,
            author: null,
            source: null,
            extension_points: [],
            disable_blockers: [],
            health: { state: "quarantined", reasons: ["fleet quarantine"] },
            quarantine_clearable: false
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)
    expect(await screen.findByRole("alert")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Re-enable after restart" })).not.toBeInTheDocument()
  })

  it("shows process and per-plugin convergence states", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [],
        convergence: {
          desired_revision: 7,
          divergence_threshold_seconds: 300,
          processes: [
            {
              hostname: "worker-a",
              role: "worker",
              state: "pending_restart",
              sync_error: "Aws::S3::Errors::NoSuchKey",
              running_revision: 6,
              running_digest: "old",
              last_heartbeat_at: "2026-11-18T12:00:00Z",
              diverged_since: "2026-11-18T11:50:00Z",
              diverged_too_long: true,
              plugins: [{ name: "weather", desired_version: "2.0.0", running_version: "1.0.0", state: "ok", reasons: [] }]
            }
          ]
        }
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText("worker-a")).toBeInTheDocument()
    expect(screen.getByText(/Aws::S3::Errors::NoSuchKey/)).toBeInTheDocument()
    expect(screen.getByText("Pending restart")).toBeInTheDocument()
    expect(screen.getByText("Diverged beyond the configured threshold")).toBeInTheDocument()
    expect(screen.getByText("weather")).toBeInTheDocument()
  })

  it("localizes plugin metadata on cards", async () => {
    i18n.addResourceBundle(
      "en",
      "localized_plugin",
      {
        plugin: {
          display_name: "Localized name",
          description: "Localized description",
          long_description: "Localized long description"
        }
      },
      true,
      true
    )
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "localized_plugin",
            display_name: "Raw name",
            display_name_i18n_key: "localized_plugin:plugin.display_name",
            description: "Raw description",
            description_i18n_key: "localized_plugin:plugin.description",
            long_description: "Raw long description",
            long_description_i18n_key: "localized_plugin:plugin.long_description",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: true,
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByRole("link", { name: "Localized name" })).toBeInTheDocument()
    expect(screen.getByText("Localized description")).toBeInTheDocument()
    expect(screen.getByText("Localized long description")).toBeInTheDocument()
  })

  it("preserves raw metadata when only the English plugin bundle exists for a non-English locale", async () => {
    i18n.addResourceBundle(
      "en",
      "localized_plugin",
      {
        plugin: {
          display_name: "English localized name",
          description: "English localized description",
          long_description: "English localized long description"
        }
      },
      true,
      true
    )
    await i18n.changeLanguage("de")
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "localized_plugin",
            display_name: "Raw name",
            display_name_i18n_key: "localized_plugin:plugin.display_name",
            description: "Raw description",
            description_i18n_key: "localized_plugin:plugin.description",
            long_description: "Raw long description",
            long_description_i18n_key: "localized_plugin:plugin.long_description",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: true,
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByRole("link", { name: "Raw name" })).toBeInTheDocument()
    expect(screen.getByText("Raw description")).toBeInTheDocument()
    expect(screen.getByText("Raw long description")).toBeInTheDocument()
    expect(screen.queryByText("English localized description")).not.toBeInTheDocument()
  })

  it("localizes plugin metadata on the detail view", async () => {
    i18n.addResourceBundle(
      "en",
      "localized_plugin",
      {
        plugin: {
          display_name: "Localized detail name",
          description: "Localized detail description",
          long_description: "Localized detail long description"
        }
      },
      true,
      true
    )
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "localized_plugin",
          display_name: "Raw name",
          display_name_i18n_key: "localized_plugin:plugin.display_name",
          description: "Raw description",
          description_i18n_key: "localized_plugin:plugin.description",
          long_description: "Raw long description",
          long_description_i18n_key: "localized_plugin:plugin.long_description",
          disable_blockers: [],
          disableable: true,
          version: "1.0.0",
          enabled: true,
          extension_points: []
        }
      })
    )

    renderDetailRoute("/admin/plugins/localized_plugin")

    expect(await screen.findByRole("heading", { name: "Localized detail name" })).toBeInTheDocument()
    expect(screen.getByText("Localized detail description")).toBeInTheDocument()
    expect(screen.getByText("Localized detail long description")).toBeInTheDocument()
  })

  it("preserves the app-shell prefix in the plugin detail back link", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "terminal",
          display_name: "Terminal",
          disable_blockers: [],
          version: "1.0.0",
          enabled: true,
          disableable: true,
          extension_points: []
        }
      })
    )

    renderRoute(
      <Routes>
        <Route path="/app-shell/admin/plugins/:name" element={<AdminPluginDetail />} />
      </Routes>,
      "/app-shell/admin/plugins/terminal"
    )

    expect(await screen.findByRole("link", { name: "Plugins" })).toHaveAttribute("href", "/app-shell/admin/plugins")
  })

  it("renders registered plugins and extension points", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "codex_agent",
            display_name: "Codex Agent",
            disable_blockers: [],
            version: "1.2.3",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: "Codex agent provider",
            homepage: "https://example.test/codex",
            author: "OpenAI",
            source: "/app/plugins/codex_agent",
            extension_points: [
              {
                extension_point: "agent_provider",
                class_name: "AgentProviders::Codex",
                availability: { status: "available", label: "Available" }
              }
            ]
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    const list = await screen.findByRole("region", { name: "Registered plugins" })
    expect(within(list).getByRole("heading", { name: "Codex Agent" })).toBeInTheDocument()
    expect(within(list).getByText("codex_agent")).toBeInTheDocument()
    expect(within(list).getByText("1.2.3")).toBeInTheDocument()
    expect(within(list).getByRole("link", { name: "Codex Agent" })).toHaveAttribute("href", "/admin/plugins/codex_agent")
    expect(within(list).queryByText("AgentProviders::Codex")).not.toBeInTheDocument()
    expect(within(list).queryByText("OpenAI")).not.toBeInTheDocument()
  })

  it("renders the plugin icon at the expected size", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "codex_agent",
            display_name: "Codex Agent",
            disable_blockers: [],
            version: "1.2.3",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            icon_url: "/plugin-icons/spqr_eagle.svg",
            author: null,
            source: null,
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    const list = await screen.findByRole("region", { name: "Registered plugins" })
    const icon = within(list).getByAltText("")
    expect(icon).toHaveAttribute("src", "/plugin-icons/spqr_eagle.svg")
    expect(icon).toHaveClass("h-5", "w-5")
  })

  it("does not render the source path", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "codex_agent",
            display_name: "Codex Agent",
            disable_blockers: [],
            version: "1.2.3",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: "/rails/plugins/codex_agent",
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })
    expect(screen.queryByText("/rails/plugins/codex_agent")).not.toBeInTheDocument()
    expect(screen.queryByText("Source")).not.toBeInTheDocument()
  })

  it("links the plugin title to the plugin detail page", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "claude_agent",
            display_name: "Claude Agent",
            disable_blockers: [],
            version: "0.1.0",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: null,
            extension_points: [
              {
                extension_point: "agent_provider",
                class_name: "AgentProviders::Claude",
                availability: { status: "available", label: "Available" }
              }
            ]
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })
    expect(screen.getByRole("link", { name: "Claude Agent" })).toHaveAttribute("href", "/admin/plugins/claude_agent")
    expect(screen.queryByRole("link", { name: "Details" })).not.toBeInTheDocument()
    expect(screen.queryByText("AgentProviders::Claude")).not.toBeInTheDocument()
  })

  it("uses semantic info tokens for required extension point status badges", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "rails",
          display_name: "Rails",
          disable_blockers: [],
          version: "1.0.0",
          enabled: true,
          disableable: true,
          default_enabled: true,
          description: null,
          homepage: null,
          author: null,
          source: null,
          docs: [],
          metrics: [],
          routes: [],
          config_schema: [],
          extension_points: [
            {
              extension_point: "rails_artifact_renderer",
              class_name: "Rails::ArtifactRenderer",
              availability: { status: "required", label: "Required" }
            }
          ]
        }
      })
    )

    renderDetailRoute("/admin/plugins/rails")

    const badge = await screen.findByText("Required")
    expect(badge.className).toContain("bg-info/10")
    expect(badge.className).toContain("text-info")
    expect(badge.className).not.toMatch(/\b(?:bg|text)-blue-/)
  })

  it("tooltips the disable button with a single blocker reason", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "claude_agent",
            display_name: "Claude Agent",
            disable_blockers: [{ kind: "open_jobs", label: "Open jobs use Claude Code", count: 27 }],
            version: "0.1.0",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: null,
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })
    const tooltipWrapper = screen.getByTitle("Open jobs use Claude Code: 27")
    expect(within(tooltipWrapper).getByRole("button", { name: "Disable" })).toBeDisabled()
  })

  it("tooltips the disable button with a summary when there are multiple blockers", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "claude_agent",
            display_name: "Claude Agent",
            disable_blockers: [
              { kind: "open_jobs", label: "Open jobs", count: 27 },
              { kind: "active_workflows", label: "Active workflows", count: 6 }
            ],
            version: "0.1.0",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: null,
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })
    const tooltipWrapper = screen.getByTitle("In use — see usage details")
    expect(within(tooltipWrapper).getByRole("button", { name: "Disable" })).toBeDisabled()
  })

  it("shows usage details in a collapsed section when there are disable blockers", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "claude_agent",
            display_name: "Claude Agent",
            disable_blockers: [
              { kind: "open_jobs", label: "Open jobs use Claude Code", count: 27 },
              { kind: "active_workflows", label: "Active workflows use Claude Code", count: 6 }
            ],
            version: "0.1.0",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: null,
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })
    expect(screen.getByText("Usage")).toBeInTheDocument()
    expect(screen.getByText("Open jobs use Claude Code: 27")).toBeInTheDocument()
    expect(screen.getByText("Active workflows use Claude Code: 6")).toBeInTheDocument()
  })

  it("renders a category filter chip via the FilterBar add-filter menu", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "codex_agent",
            display_name: "Codex Agent",
            disable_blockers: [],
            version: "1.2.3",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: "Codex agent provider",
            homepage: null,
            author: null,
            source: null,
            extension_points: []
          }
        ],
        filter: { and: [] },
        controls: { filter_schema: pluginFilterSchema }
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    expect(screen.getByRole("button", { name: "Enabled list" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Experimental list" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Author text" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Extension point list" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Category list" })).toBeInTheDocument()
    // The search chip is the pinned free-text search field: it no longer
    // appears in the generic field/operator/value list, even with an
    // empty query.
    expect(screen.queryByRole("button", { name: "Search text" })).not.toBeInTheDocument()
  })

  it("pins the search chip as a free-text search suggestion once the operator types at least two characters", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      return Promise.resolve(
        jsonResponse({
          plugins: [
            {
              name: "codex_agent",
              display_name: "Codex Agent",
              disable_blockers: [],
              version: "1.2.3",
              enabled: true,
              disableable: true,
              default_enabled: true,
              description: "Codex agent provider",
              homepage: null,
              author: null,
              source: null,
              extension_points: []
            }
          ],
          filter: url.includes("q=") ? { and: [{ field: "search", op: "contains", value: "codex" }] } : { and: [] },
          controls: { filter_schema: pluginFilterSchema }
        })
      )
    })

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    expect(screen.queryByText(/^Search for /)).not.toBeInTheDocument()

    fireEvent.change(screen.getByPlaceholderText("Search filters..."), { target: { value: "codex" } })
    expect(screen.getByText("Search for codex")).toBeInTheDocument()

    fireEvent.click(screen.getByText("Search for codex"))

    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith(expect.stringContaining("q="), expect.anything()))
    expect(await screen.findByRole("button", { name: "Search contains codex" })).toBeInTheDocument()
  })

  it("filters plugins by the category chip and shows a filtered empty state", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url.includes("q=")) {
        return Promise.resolve(
          jsonResponse({
            plugins: [],
            filter: { and: [{ field: "category", op: "is", value: "language" }] },
            controls: { filter_schema: pluginFilterSchema }
          })
        )
      }
      return Promise.resolve(
        jsonResponse({
          plugins: [
            {
              name: "codex_agent",
              display_name: "Codex Agent",
              disable_blockers: [],
              version: "1.2.3",
              enabled: true,
              disableable: true,
              default_enabled: true,
              description: "Codex agent provider",
              homepage: null,
              author: null,
              source: null,
              extension_points: []
            }
          ],
          filter: { and: [] },
          controls: { filter_schema: pluginFilterSchema }
        })
      )
    })

    renderRoute(<AdminPlugins />)

    await screen.findByRole("region", { name: "Registered plugins" })

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Category list" }))

    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith(expect.stringContaining("q="), expect.anything()))
    expect(await screen.findByText("No plugins match your search")).toBeInTheDocument()
    expect(screen.getByText("Try a different name, description, or category.")).toBeInTheDocument()
  })

  it("shows an empty state when no plugins are registered", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ plugins: [] }))

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText("No plugins registered")).toBeInTheDocument()
    expect(screen.getByText("Registered plugin manifests will appear here after plugin engines load.")).toBeInTheDocument()
  })

  it("reloads the page after disabling a plugin", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/disable") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ plugins: [] }))
      }
      return Promise.resolve(
        jsonResponse({
          plugins: [
            {
              name: "codex_agent",
              display_name: "Codex Agent",
              disable_blockers: [],
              disableable: true,
              version: "1.2.3",
              enabled: true,
              description: "Codex agent provider",
              extension_points: []
            }
          ]
        })
      )
    })

    renderRoute(<AdminPlugins />)

    fireEvent.click(await screen.findByRole("button", { name: "Disable" }))

    await waitFor(() => expect(reloadMock).toHaveBeenCalled())
  })

  it("renders declared dependency relationships", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "ruby",
            display_name: "Ruby",
            disable_blockers: [],
            version: "1.0.0",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: null,
            extension_points: [],
            depends_on: [],
            dependents: ["rails"]
          },
          {
            name: "rails",
            display_name: "Rails",
            disable_blockers: [],
            version: "1.0.0",
            enabled: true,
            disableable: true,
            default_enabled: true,
            description: null,
            homepage: null,
            author: null,
            source: null,
            extension_points: [],
            depends_on: ["ruby"],
            dependents: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    const list = await screen.findByRole("region", { name: "Registered plugins" })
    const rubyCard = within(list).getByRole("heading", { name: "Ruby" }).closest("article") as HTMLElement
    expect(within(rubyCard).getByText("Required by:")).toBeInTheDocument()
    expect(within(rubyCard).getByText("rails")).toBeInTheDocument()

    const railsCard = within(list).getByRole("heading", { name: "Rails" }).closest("article") as HTMLElement
    expect(within(railsCard).getByText("Depends on:")).toBeInTheDocument()
    expect(within(railsCard).getByText("ruby")).toBeInTheDocument()
  })

  it("shows a cascade confirmation instead of reloading when the plugin has enabled dependents", async () => {
    let confirmed = false
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/disable") && init?.method === "POST") {
        const body = init?.body ? JSON.parse(String(init.body)) : {}
        if (body.confirm_cascade) {
          confirmed = true
          return Promise.resolve(jsonResponse({ plugins: [] }))
        }
        return Promise.resolve(
          jsonResponse({
            requires_confirmation: true,
            plugin_name: "ruby",
            dependents: ["rails"]
          })
        )
      }
      return Promise.resolve(
        jsonResponse({
          plugins: [
            {
              name: "ruby",
              display_name: "Ruby",
              disable_blockers: [],
              disableable: true,
              version: "1.0.0",
              enabled: true,
              description: null,
              extension_points: []
            }
          ]
        })
      )
    })

    renderRoute(<AdminPlugins />)

    fireEvent.click(await screen.findByRole("button", { name: "Disable" }))

    expect(await screen.findByText("Other enabled plugins depend on this one")).toBeInTheDocument()
    expect(screen.getByText("rails")).toBeInTheDocument()
    expect(reloadMock).not.toHaveBeenCalled()

    fireEvent.click(screen.getByRole("button", { name: "Disable all" }))

    await waitFor(() => expect(reloadMock).toHaveBeenCalled())
    expect(confirmed).toBe(true)
  })

  it("cancels the cascade confirmation without disabling", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/disable") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            requires_confirmation: true,
            plugin_name: "ruby",
            dependents: ["rails"]
          })
        )
      }
      return Promise.resolve(
        jsonResponse({
          plugins: [
            {
              name: "ruby",
              display_name: "Ruby",
              disable_blockers: [],
              disableable: true,
              version: "1.0.0",
              enabled: true,
              description: null,
              extension_points: []
            }
          ]
        })
      )
    })

    renderRoute(<AdminPlugins />)

    fireEvent.click(await screen.findByRole("button", { name: "Disable" }))
    await screen.findByText("Other enabled plugins depend on this one")

    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))

    expect(screen.queryByText("Other enabled plugins depend on this one")).not.toBeInTheDocument()
    expect(reloadMock).not.toHaveBeenCalled()
  })

  it("navigates to the detail page after enabling a plugin", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/enable") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ plugins: [] }))
      }
      return Promise.resolve(
        jsonResponse({
          plugins: [
            {
              name: "codex_agent",
              display_name: "Codex Agent",
              disable_blockers: [],
              disableable: true,
              version: "1.2.3",
              enabled: false,
              description: "Codex agent provider",
              extension_points: []
            }
          ]
        })
      )
    })

    renderRoute(
      <Routes>
        <Route path="/admin/plugins" element={<AdminPlugins />} />
        <Route path="/admin/plugins/:name" element={<div>Plugin detail route</div>} />
      </Routes>
    )

    fireEvent.click(await screen.findByRole("button", { name: "Enable" }))

    expect(await screen.findByText("Plugin detail route")).toBeInTheDocument()
    expect(reloadMock).not.toHaveBeenCalled()
  })

  it("badges experimental plugins and offers a direct beta-mode opt-in while blocked", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/admin/settings") && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ settings: {}, message: "Settings updated." }))
      }
      return Promise.resolve(
        jsonResponse({
          beta_mode_enabled: false,
          plugins: [
            {
              name: "terminal",
              display_name: "Terminal",
              disable_blockers: [],
              disableable: true,
              version: "1.0.0",
              enabled: false,
              experimental: true,
              description: "Interactive shells",
              extension_points: []
            }
          ]
        })
      )
    })

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText("Experimental")).toBeInTheDocument()
    expect(screen.getByText("This plugin is available in this Syrus build, but this instance has not enabled beta mode.")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Enable beta mode" }))

    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/admin/settings", expect.objectContaining({ method: "PATCH" })))
    expect(reloadMock).toHaveBeenCalled()
  })

  it("renders plugin detail sections with docs, metrics, routes, config, and a provided link", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "terminal",
          display_name: "Terminal",
          disable_blockers: [],
          version: "1.0.0",
          enabled: true,
          disableable: true,
          default_enabled: false,
          health: { state: "degraded", reasons: ["Relay host is unavailable"] },
          category: "tooling",
          category_label: "Tooling",
          description: "Interactive shells",
          long_description: "Runs a real PTY.",
          homepage: "https://example.test/terminal",
          icon_url: "/plugin-icons/terminal.svg",
          author: "Thomas",
          source: "/app/plugins/terminal",
          links: [{ label: "Open Terminal", href: "/terminal", description: "Primary surface", kind: "surface", enabled_only: true }],
          docs: [
            {
              title: "Terminal",
              path: "plugins/terminal/docs/syrus_docs/terminal-reference-with-a-long-mobile-path.md",
              body: "# Terminal\n\n## Enabling\n\nEnable it.\n\n```sh\nbin/terminal-session --workflow extremely-long-workflow-identifier --workspace /very/long/path/that/should/stay/inside/the/doc/card\n```"
            }
          ],
          metrics: [{ name: "syrus_terminal_sessions_total", type: "counter", tags: ["outcome"], comment: "Sessions", available: true }],
          routes: [{ verb: "GET", path: "/api/v1/app/terminal_sessions", controller: "api/v1/app/terminal_sessions#index" }],
          config_schema: [{ key: "hostname", label: "Hostname", type: "string" }],
          config: { hostname: "worker" },
          extension_points: [
            {
              extension_point: "sidebar_page",
              class_name: "Terminal::SidebarPages",
              availability: { status: "registered", label: "Registered" }
            }
          ],
          capabilities: [
            {
              family: "ecosystem",
              capability: "detect_prepare",
              provider: "Terminal::Ecosystem",
              key: "terminal",
              tier: "stable",
              priority: 10
            }
          ],
          depends_on: [],
          optionally_depends_on: [],
          conflicts_with: [],
          dependents: []
        }
      })
    )

    renderDetailRoute()

    expect((await screen.findAllByRole("heading", { name: "Terminal" })).length).toBeGreaterThan(0)
    expect(screen.getByRole("link", { name: "Open Terminal" })).toHaveAttribute("href", "/terminal")
    expect(screen.getByText("Runs a real PTY.")).toBeInTheDocument()
    expect(screen.getByText("Health: Degraded")).toBeInTheDocument()
    expect(screen.getByText("Relay host is unavailable")).toBeInTheDocument()
    expect(screen.getByText("Hostname")).toBeInTheDocument()
    expect(screen.getByText("worker")).toBeInTheDocument()
    expect(screen.getByText("plugins/terminal/docs/syrus_docs/terminal-reference-with-a-long-mobile-path.md")).toHaveClass("break-all")
    expect(screen.getByText("Enabling")).toBeInTheDocument()
    expect(screen.getByTestId("plugin-doc-card")).toHaveClass("min-w-0", "overflow-hidden")
    expect(screen.getByText(/bin\/terminal-session/).closest(".plugin-docs-prose")).toBeInTheDocument()
    expect(screen.getByText(/bin\/terminal-session/).closest(".overflow-x-auto")).toBeInTheDocument()
    expect(screen.getByText("syrus_terminal_sessions_total")).toBeInTheDocument()
    expect(screen.getByText("Sessions")).toBeInTheDocument()
    expect(screen.getByText("GET /api/v1/app/terminal_sessions")).toBeInTheDocument()
    expect(screen.getByText("Terminal::SidebarPages")).toBeInTheDocument()
    expect(screen.getByText("detect_prepare")).toBeInTheDocument()
    expect(screen.getByText("Terminal::Ecosystem")).toBeInTheDocument()
    expect(screen.getByText("Terminal::Ecosystem implements ecosystem: detect_prepare")).toBeInTheDocument()
    const capability = screen.getByRole("row", { name: /detect_prepare.*Terminal::Ecosystem/ })
    expect(within(capability).getByRole("cell", { name: "terminal" })).toBeInTheDocument()
    expect(screen.getAllByText("terminal").some((label) => !capability.contains(label))).toBe(true)
    expect(screen.getByText("/app/plugins/terminal")).toBeInTheDocument()

    const homepageLinks = screen.getAllByRole("link", { name: "https://example.test/terminal" })
    expect(homepageLinks.length).toBeGreaterThan(0)
    homepageLinks.forEach((link) => {
      expect(link).toHaveAttribute("href", "https://example.test/terminal")
      expect(link).toHaveAttribute("target", "_blank")
      expect(link).toHaveAttribute("rel", "noreferrer")
    })
  })

  it("shows external plugin host API findings with file and line", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "external",
          display_name: "External",
          disable_blockers: [],
          version: "1.0.0",
          enabled: true,
          disableable: true,
          extension_points: [],
          health: {
            state: "warning",
            reasons: ["1 unsupported host API reference"],
            host_surface: {
              public: [],
              unlisted: [{ constant: "InternalService", tier: "unlisted", path: "lib/external.rb", line: 7 }],
              dynamic: []
            }
          }
        }
      })
    )

    renderDetailRoute("/admin/plugins/external")

    expect(await screen.findByText("Host API findings")).toBeInTheDocument()
    expect(screen.getByText(/InternalService.*lib\/external\.rb:7/)).toBeInTheDocument()
  })

  it("shows public API evidence and the derived minimum for an underdeclared requirement", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "external",
          display_name: "External",
          disable_blockers: [],
          version: "1.0.0",
          enabled: true,
          disableable: true,
          extension_points: [],
          health: {
            state: "warning",
            reasons: ["requires_syrus starts at 0.1.0, below the derived minimum 0.2.0"],
            host_surface: {
              public: [{ constant: "AgentInvocation", tier: "public", path: "lib/external.rb", line: 4 }],
              unlisted: [],
              dynamic: [],
              minimum_syrus_version: "0.2.0"
            }
          }
        }
      })
    )

    renderDetailRoute("/admin/plugins/external")

    expect(await screen.findByText("Host API findings")).toBeInTheDocument()
    expect(screen.getByText(/Derived minimum Syrus version/)).toHaveTextContent("0.2.0")
    expect(screen.getByText(/AgentInvocation.*lib\/external\.rb:4/)).toBeInTheDocument()
  })

  it("renders detail empty states and hides enabled-only links while disabled", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "quiet",
          display_name: "Quiet",
          disable_blockers: [],
          version: "1.0.0",
          enabled: false,
          disableable: true,
          default_enabled: false,
          category: null,
          category_label: null,
          description: null,
          long_description: null,
          homepage: null,
          icon_url: null,
          author: null,
          source: null,
          links: [{ label: "Open Quiet", href: "/quiet", kind: "surface", enabled_only: true }],
          docs: [],
          metrics: [],
          routes: [],
          config_schema: [],
          config: {},
          extension_points: [],
          depends_on: [],
          optionally_depends_on: [],
          conflicts_with: [],
          dependents: []
        }
      })
    )

    renderDetailRoute("/admin/plugins/quiet")

    expect(await screen.findByRole("heading", { name: "Quiet" })).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Open Quiet" })).not.toBeInTheDocument()
    expect(screen.getByText("No config declared.")).toBeInTheDocument()
    expect(screen.getByText("No plugin docs found.")).toBeInTheDocument()
    expect(screen.getByText("No plugin metrics declared.")).toBeInTheDocument()
    expect(screen.getByText("No extension points registered.")).toBeInTheDocument()
    expect(screen.getByText("No routes declared.")).toBeInTheDocument()
  })

  it("reloads the page after disabling a plugin from the detail page", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/disable") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ plugins: [] }))
      }
      return Promise.resolve(
        jsonResponse({
          plugin: {
            name: "terminal",
            display_name: "Terminal",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: true,
            default_enabled: false,
            description: null,
            docs: [],
            metrics: [],
            routes: [],
            config_schema: [],
            extension_points: []
          }
        })
      )
    })

    renderDetailRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Disable" }))

    await waitFor(() => expect(reloadMock).toHaveBeenCalled())
  })

  it("reloads the page after enabling a plugin from the detail page", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/enable") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ plugins: [] }))
      }
      return Promise.resolve(
        jsonResponse({
          plugin: {
            name: "terminal",
            display_name: "Terminal",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: false,
            default_enabled: false,
            description: null,
            docs: [],
            metrics: [],
            routes: [],
            config_schema: [],
            extension_points: []
          }
        })
      )
    })

    renderDetailRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Enable" }))

    await waitFor(() => expect(reloadMock).toHaveBeenCalled())
  })

  it("shows a cascade confirmation on the detail page instead of reloading when the plugin has enabled dependents", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/disable") && init?.method === "POST") {
        const body = init?.body ? JSON.parse(String(init.body)) : {}
        if (body.confirm_cascade) {
          return Promise.resolve(jsonResponse({ plugins: [] }))
        }
        return Promise.resolve(
          jsonResponse({
            requires_confirmation: true,
            plugin_name: "ruby",
            dependents: ["rails"]
          })
        )
      }
      return Promise.resolve(
        jsonResponse({
          plugin: {
            name: "ruby",
            display_name: "Ruby",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: true,
            default_enabled: true,
            description: null,
            docs: [],
            metrics: [],
            routes: [],
            config_schema: [],
            extension_points: []
          }
        })
      )
    })

    renderDetailRoute("/admin/plugins/ruby")

    fireEvent.click(await screen.findByRole("button", { name: "Disable" }))

    expect(await screen.findByText("Other enabled plugins depend on this one")).toBeInTheDocument()
    expect(screen.getByText("rails")).toBeInTheDocument()
    expect(reloadMock).not.toHaveBeenCalled()

    fireEvent.click(screen.getByRole("button", { name: "Disable all" }))

    await waitFor(() => expect(reloadMock).toHaveBeenCalled())
  })

  it("disables the detail page's disable button with a tooltip when the plugin is in use", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugin: {
          name: "claude_agent",
          display_name: "Claude Agent",
          disable_blockers: [{ kind: "open_jobs", label: "Open jobs use Claude Code", count: 27 }],
          disableable: true,
          version: "0.1.0",
          enabled: true,
          default_enabled: true,
          description: null,
          docs: [],
          metrics: [],
          routes: [],
          config_schema: [],
          extension_points: []
        }
      })
    )

    renderDetailRoute("/admin/plugins/claude_agent")

    await screen.findByRole("heading", { name: "Claude Agent" })
    const tooltipWrapper = screen.getByTitle("Open jobs use Claude Code: 27")
    expect(within(tooltipWrapper).getByRole("button", { name: "Disable" })).toBeDisabled()
    expect(screen.getByText("Usage")).toBeInTheDocument()
    expect(screen.getByText("Open jobs use Claude Code: 27")).toBeInTheDocument()
  })

  it("shows why a disabled plugin is worth enabling, with the evidence behind it", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "python",
            display_name: "Python",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: false,
            description: "Python support",
            extension_points: [],
            recommendation: { reason: "Python repositories get pytest grader detail.", evidence: "acme/api, acme/tools" }
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText(/Python repositories get pytest grader detail/)).toBeInTheDocument()
    expect(screen.getByText("(acme/api, acme/tools)")).toBeInTheDocument()
  })

  it("says nothing extra about a plugin with no recommendation", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "python",
            display_name: "Python",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: false,
            description: "Python support",
            extension_points: []
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    await screen.findByText("Python support")
    expect(screen.queryByText(/Suggested for this instance/)).not.toBeInTheDocument()
  })

  it.each([
    ["confirmChanges", "change"],
    ["deleteRelease", "release"]
  ])("explains an expired %s selection and restores the installer only on Close", async (command, type) => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input).includes("plugin_installer?")) return jsonResponse({ error: { code: "stale_target", message: "Choose the action again." } }, 409)
      return jsonResponse({ plugins: [], registries: [], entries: [], pending_changes: [], installations: [] })
    })
    renderRoute(<AdminPlugins />, "/admin/plugins?releaseAction=" + command + "&account=1&type=" + type + "&id=99&revision=expired")
    expect(await screen.findByRole("alert")).toHaveTextContent("Choose the action again.")
    expect(screen.queryByLabelText("Registry URL")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Close" }))
    expect(await screen.findByLabelText("Registry URL")).toBeVisible()
  })

  it("keeps the deletion confirmation bound to the selected release and allows cancellation", async () => {
    const deletes: URL[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "https://example.test")
      if (init?.method === "DELETE") {
        deletes.push(url)
        return jsonResponse(undefined, 204)
      }
      if (url.pathname.endsWith("plugin_installer"))
        return jsonResponse({
          publication: "published",
          pending_changes: [],
          installations: [],
          available_releases: [{ id: 7, name: "weather", version: "1.0", source: "upload", trust_label: "unsigned_local" }]
        })
      return jsonResponse({ plugins: [] })
    })
    renderRoute(<AdminPlugins />, "/admin/plugins?releaseAction=deleteRelease&account=1&type=release&id=7&revision=v2")
    const button = await screen.findByRole("button", { name: "Delete weather 1.0" })
    expect(button).toHaveFocus()
    fireEvent.click(button)
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
    expect(deletes).toEqual([])
    fireEvent.click(button)
    fireEvent.click(screen.getByRole("button", { name: "Permanently delete weather 1.0" }))
    expect(await screen.findByRole("status")).toHaveTextContent("Operation completed.")
    expect(deletes[0].pathname).toMatch(/releases\/7$/)
    expect(deletes[0].searchParams.get("target[revision]")).toBe("v2")
  })

  it("opens the external tab and focuses the selected change without confirming it", async () => {
    const writes: string[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      if (init?.method === "POST") writes.push(String(input))
      if (String(input).includes("plugin_installer?"))
        return jsonResponse({
          installations: [],
          pending_changes: ["first", "second"].map((name, i) => ({
            id: i + 1,
            name,
            version: "1.0",
            action: "install",
            capability_diff: {},
            capability_manifest: {}
          }))
        })
      return jsonResponse({ plugins: [], registries: [], entries: [] })
    })
    renderRoute(<AdminPlugins />, "/admin/plugins?releaseAction=confirmChanges&account=1&type=change&id=2&revision=v1")
    expect(await screen.findByText("second 1.0")).toBeVisible()
    expect(document.activeElement).toHaveTextContent("second 1.0")
    expect(document.activeElement).not.toHaveTextContent("first 1.0")
    expect(screen.queryByText("first 1.0")).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Registry URL")).not.toBeInTheDocument()
    expect(writes).toEqual([])
    fireEvent.click(screen.getByRole("button", { name: "Install second 1.0" }))
    expect(await screen.findByRole("status")).toHaveTextContent("Operation completed.")
    const submitted = new URL(writes[0], "https://example.test")
    expect(submitted.pathname).toMatch(/changes\/2\/confirm$/)
    expect(submitted.searchParams.get("target[revision]")).toBe("v1")
  })

  it("renders pending installer capability differences and the disclosure confirmation", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url.includes("plugin_installer")) {
        return Promise.resolve(
          jsonResponse({
            installations: [{ name: "calendar", version: "3.0.0", source: "registry", trust_label: "official", digest: "abc", health: "healthy" }],
            available_releases: [{ id: 3, name: "weather", version: "1.0.0", source: "upload", trust_label: "verified" }],
            pending_changes: [
              {
                id: 4,
                name: "weather",
                action: "update",
                version: "2.0.0",
                source: "upload",
                trust_label: "verified",
                capability_manifest: { routes: ["/weather"] },
                capability_diff: { routes: { added: ["/weather"], removed: ["/forecast"] } }
              }
            ]
          })
        )
      }
      return Promise.resolve(jsonResponse({ plugins: [] }))
    })

    renderRoute(<AdminPlugins />)
    fireEvent.click(screen.getByRole("button", { name: "External" }))

    expect(await screen.findByText("weather 2.0.0")).toBeInTheDocument()
    expect(screen.getByText("Adds access to")).toBeVisible()
    expect(screen.getByText("Routes · /weather")).toBeVisible()
    expect(screen.getByText("Removes access to")).toBeVisible()
    expect(screen.getByText("Routes · /forecast")).toBeVisible()
    expect(screen.getByText(/It does not limit what their code can do/)).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Update weather to 2.0.0" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Install weather 1.0.0" })).toBeInTheDocument()
    expect(screen.getByText("Loaded and healthy")).toBeVisible()

    await act(async () => {
      await i18n.changeLanguage("de")
    })
    expect(screen.getByText(/Aus der Registry · Offiziell/)).toBeVisible()
    expect(screen.getByText(/weather 1\.0\.0 · Hochgeladen/)).toBeVisible()
    expect(screen.getByRole("button", { name: "weather auf 2.0.0 aktualisieren" })).toBeVisible()
  })

  it.each([200, 500])("reloads after a committed removal fails to publish and shows the server error (HTTP %i)", async (status) => {
    let saved = false
    const message = `Permission denied - /storage/plugins/desired/manifest.json.sig.tmp-${"a".repeat(64)}`
    const path = "/api/v1/app/admin/plugin_installer"
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input) === path + "/changes/7/confirm") {
        saved = true
        return jsonResponse({ error: { code: "plugin_change_saved", message } }, status)
      }
      if (String(input) === path)
        return jsonResponse({
          publication: saved ? "unpublished" : "published",
          installations: saved ? [] : [{ name: "weather", version: "1.0", source: "upload", health: "healthy", trust_label: "unsigned_local" }],
          pending_changes: saved
            ? []
            : [
                {
                  id: 7,
                  name: "weather",
                  action: "remove",
                  capability_diff: { public_host_apis: { added: [], removed: ["Syrus::Host::ToolContext"] } }
                }
              ]
        })
      return jsonResponse({ plugins: [] })
    })
    renderRoute(<AdminPlugins />)
    fireEvent.click(screen.getByRole("button", { name: "External" }))
    expect(await screen.findByText("Removes access to")).toBeVisible()
    expect(screen.getByText("Public Syrus APIs · Syrus::Host::ToolContext")).toBeVisible()
    expect(screen.queryByText("Adds access to")).toBeNull()
    expect(screen.queryByText(/\+—/)).toBeNull()
    fireEvent.click(screen.getByRole("button", { name: "Remove weather" }))
    const alert = await screen.findByText(`weather was removed, but publishing the plugin changes failed. ${message}`)
    expect(alert).toBeVisible()
    expect(alert).toHaveClass("[overflow-wrap:anywhere]")
    expect(screen.queryByText("Remove weather")).toBeNull()
    expect(screen.getByRole("button", { name: "Retry publishing" })).toBeVisible()
    expect(screen.queryByRole("button", { name: "Apply changes" })).toBeNull()
  })

  it("refreshes the selected release after staging, discarding, confirming and deleting", async () => {
    const path = "/api/v1/app/admin/plugin_installer"
    let pending = false
    let deleted = false
    let confirmed = false
    const release = { id: 5, name: "weather", version: "1.0", source: "upload", trust_label: "unsigned_local", digest: "abc" }
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = String(input)
      if (url === path + "/stage_release") pending = true
      if (url === path + "/changes/4" && init?.method === "DELETE") pending = false
      if (url === path + "/releases/6" && init?.method === "DELETE") deleted = true
      if (url === path + "/changes/4/confirm") {
        confirmed = true
        pending = false
      }
      if (url === path)
        return jsonResponse({
          publication: "published",
          apply_required: confirmed,
          installations: confirmed ? [{ ...release, health: "pending_restart" }] : [],
          available_releases: deleted ? [] : [release, { ...release, id: 6, version: "2.0" }].slice(confirmed ? 1 : 0),
          pending_changes: pending
            ? [
                {
                  ...release,
                  id: 4,
                  release_id: 5,
                  action: "install",
                  capability_diff: { routes: { added: ["/forecast"], removed: [] } }
                }
              ]
            : []
        })
      return jsonResponse({ plugins: [] })
    })
    renderRoute(<AdminPlugins />)
    fireEvent.click(screen.getByRole("button", { name: "External" }))
    fireEvent.click(await screen.findByRole("button", { name: "Install weather 1.0" }))
    expect(await screen.findByText("Adds access to")).toBeVisible()
    expect(screen.queryByText("Removes access to")).toBeNull()
    expect(screen.getByText("Routes · /forecast")).toBeVisible()
    expect(latestJsonRequest(fetchMock, "POST", path + "/stage_release").body).toMatchObject({ release_id: 5 })
    fireEvent.click(screen.getByRole("button", { name: "Discard change for weather" }))
    await waitFor(() => expect(screen.queryByText("Adds access to")).toBeNull())
    fireEvent.click(screen.getByRole("button", { name: "Install weather 1.0" }))
    await screen.findByText("Adds access to")
    fireEvent.click(screen.getByRole("button", { name: "Install weather 1.0" }))
    expect(await screen.findByRole("button", { name: "Apply changes" })).toBeVisible()
    expect(screen.queryByText("Adds access to")).toBeNull()
    expect(screen.getByText(/Waiting for restart/)).toBeVisible()
    fireEvent.click(screen.getByRole("button", { name: "Delete weather 2.0" }))
    fireEvent.click(screen.getByRole("button", { name: "Permanently delete weather 2.0" }))
    await waitFor(() => expect(screen.queryByText("Uploaded releases")).toBeNull())
  })

  it("offers publication before restart and labels degraded plugins and unchanged access", async () => {
    const path = "/api/v1/app/admin/plugin_installer"
    let published = false
    let applyAttempts = 0
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = String(input)
      if (url === path + "/publish" && init?.method === "POST") published = true
      if (url === path + "/apply" && init?.method === "POST") {
        applyAttempts++
        if (applyAttempts === 1) return jsonResponse({ error: { code: "plugin_apply_failed", message: "Restart unavailable" } }, 500)
      }
      if (url === path)
        return jsonResponse({
          publication: published ? "published" : "unpublished",
          apply_required: published && applyAttempts < 2,
          installations: [{ name: "weather", version: "1.0", source: "upload", trust_label: "verified", health: published ? "degraded" : "unpublished" }],
          pending_changes: [{ id: 9, name: "weather", version: "2.0", action: "update", capability_diff: {} }]
        })
      return jsonResponse({ plugins: [] })
    })
    renderRoute(<AdminPlugins />)
    fireEvent.click(screen.getByRole("button", { name: "External" }))
    expect(await screen.findByText("Not yet published")).toBeVisible()
    expect(screen.getByText("No changes to declared access.")).toBeVisible()
    expect(screen.queryByText("Apply changes")).toBeNull()
    fireEvent.click(screen.getByRole("button", { name: "Retry publishing" }))
    fireEvent.click(await screen.findByRole("button", { name: "Apply changes" }))
    expect(await screen.findByText("Restart unavailable")).toBeVisible()
    const retry = screen.getByRole("button", { name: "Apply changes" })
    await waitFor(() => expect(retry).toBeEnabled())
    fireEvent.click(retry)
    await waitFor(() => expect(screen.queryByText("Apply changes")).toBeNull())
    expect(screen.queryByText("Restart unavailable")).toBeNull()
    expect(screen.getByText(/Degraded. Check plugin errors/)).toBeVisible()
  })

  it.each(["id=2&revision=expired", "revision=missing"])("withholds registry controls on a stale handoff (%s)", async (selection) => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input).includes("/registries?")) return jsonResponse({ error: { code: "stale_target", message: "Choose the action again." } }, 409)
      return jsonResponse({ plugins: [], registries: [{ id: 2, enabled: true, name: "replacement" }], entries: [] })
    })
    renderRoute(<AdminPlugins />, "/admin/plugins?releaseAction=editRegistry&account=1&type=registry&" + selection)
    expect(await screen.findByRole("alert")).toHaveTextContent("Choose the action again.")
    expect(screen.queryByRole("button", { name: "Disable" })).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Registry URL")).not.toBeInTheDocument()
  })

  it.each([
    ["editRegistry", "Disable", "PATCH"],
    ["removeRegistry", "Remove", "DELETE"]
  ])("binds %s to the reviewed registry through submission", async (command, label, method) => {
    const requests: URL[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "https://example.test")
      if (url.pathname.includes("/registries")) {
        requests.push(url)
        if (init?.method === method) return jsonResponse({ error: { code: "stale_target", message: "Selection expired." } }, 409)
        return jsonResponse({ registries: [{ id: 2, enabled: true, name: "partners", url: "https://partners.example" }] })
      }
      return jsonResponse({ plugins: [], entries: [] })
    })
    renderRoute(<AdminPlugins />, "/admin/plugins?releaseAction=" + command + "&account=1&type=registry&id=2&revision=v1")
    const button = await screen.findByRole("button", { name: label })
    expect(button).toHaveFocus()
    fireEvent.click(button)
    expect(await screen.findByRole("alert")).toHaveTextContent("Selection expired.")
    expect(button).not.toBeInTheDocument()
    for (const url of requests) {
      expect(Object.fromEntries(url.searchParams)).toMatchObject({
        command,
        account: "1",
        "target[id]": "2",
        "target[type]": "registry",
        "target[revision]": "v1"
      })
    }
  })

  it("manages registry states and confirms additions with inline API errors", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/registries") && init?.method === "POST")
        return Promise.resolve(jsonResponse({ error: { message: "URL has already been taken" } }, 422))
      if (url.endsWith("/registries/2") && init?.method === "PATCH") return Promise.resolve(jsonResponse({ id: 2, enabled: false }))
      if (url.endsWith("/registries/2") && init?.method === "DELETE") return Promise.resolve(jsonResponse(undefined, 204))
      if (url.endsWith("/registries"))
        return Promise.resolve(
          jsonResponse({
            registries: [
              {
                id: 1,
                name: "canonical",
                url: "https://canonical.example",
                enabled: true,
                canonical: true,
                read_only: false,
                last_refresh_at: "2026-11-20T12:00:00Z",
                entry_count: 4,
                error: null,
                stale: false,
                healthy: true
              },
              {
                id: 2,
                name: "partners",
                url: "https://partners.example",
                enabled: true,
                canonical: false,
                read_only: false,
                last_refresh_at: null,
                entry_count: 2,
                error: "unreachable",
                stale: true,
                healthy: false
              },
              {
                id: 3,
                name: "environment",
                url: "https://env.example",
                enabled: true,
                canonical: false,
                read_only: true,
                last_refresh_at: null,
                entry_count: 0,
                error: null,
                stale: false,
                healthy: false
              }
            ]
          })
        )
      if (url.includes("/catalog")) return Promise.resolve(jsonResponse({ configured: true, errors: {}, stale: false, stale_registries: [], entries: [] }))
      if (url.endsWith("plugin_installer")) return Promise.resolve(jsonResponse({ installations: [], available_releases: [], pending_changes: [] }))
      return Promise.resolve(jsonResponse({ plugins: [] }))
    })
    renderRoute(<AdminPlugins />)
    fireEvent.click(screen.getByRole("button", { name: "External" }))
    expect(await screen.findByText("Canonical")).toBeInTheDocument()
    expect(screen.getByText("Environment-provided · read-only")).toBeInTheDocument()
    expect(screen.getByText("Cached data is stale.")).toBeInTheDocument()
    expect(screen.getByText("unreachable")).toBeInTheDocument()
    const registry = (name: string) => screen.getByText(name).closest("div.rounded") as HTMLElement
    expect(within(registry("canonical")).getByRole("button", { name: "Disable" })).toBeEnabled()
    expect(within(registry("canonical")).queryByRole("button", { name: "Remove" })).not.toBeInTheDocument()
    expect(within(registry("environment")).queryByRole("button", { name: /Disable|Remove/ })).not.toBeInTheDocument()
    const partnersCard = registry("partners")
    fireEvent.click(within(partnersCard).getByRole("button", { name: "Disable" }))
    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith(expect.stringMatching(/registries\/2$/), expect.objectContaining({ method: "PATCH" })))
    fireEvent.click(within(partnersCard).getByRole("button", { name: "Remove" }))
    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith(expect.stringMatching(/registries\/2$/), expect.objectContaining({ method: "DELETE" })))
    fireEvent.change(screen.getByLabelText("Registry URL"), { target: { value: "https://partners.example" } })
    fireEvent.click(screen.getByRole("button", { name: "Review registry" }))
    expect(screen.getByText(/trust labels apply only within this registry/i)).toBeInTheDocument()
    expect(screen.getAllByText(/It does not limit what their code can do/).length).toBeGreaterThan(0)
    fireEvent.click(screen.getByRole("button", { name: "Confirm and add" }))
    expect(await screen.findByText("URL has already been taken")).toBeInTheDocument()
    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/admin/plugin_installer/registries", expect.objectContaining({ method: "POST" }))
  })

  it("keeps registry collisions separate, filters sources, and installs from the selected registry", async () => {
    const releases = [
      {
        name: "weather",
        version: "1.0.0",
        description: "Canonical weather",
        trust_label: "official",
        registry_name: "canonical",
        registry_id: 1,
        registry_canonical: true
      },
      {
        name: "weather",
        version: "1.0.0",
        description: "Partner weather",
        trust_label: "verified",
        registry_name: "partners",
        registry_id: 2,
        registry_canonical: false
      }
    ]
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.includes("stage_release") && init?.method === "POST") return Promise.resolve(jsonResponse({ id: 8 }))
      if (url.endsWith("/registries")) return Promise.resolve(jsonResponse({ registries: [] }))
      if (url.includes("/catalog"))
        return Promise.resolve(
          jsonResponse({
            configured: true,
            errors: { broken: "timeout" },
            stale: true,
            stale_registries: ["broken"],
            entries: releases.filter((entry) => !url.includes("registry=partners") || entry.registry_name === "partners")
          })
        )
      if (url.endsWith("plugin_installer")) return Promise.resolve(jsonResponse({ installations: [], available_releases: [], pending_changes: [] }))
      return Promise.resolve(jsonResponse({ plugins: [] }))
    })
    renderRoute(<AdminPlugins />)
    fireEvent.click(screen.getByRole("button", { name: "External" }))
    expect(await screen.findByText("Canonical weather")).toBeInTheDocument()
    expect(screen.getByText("Partner weather")).toBeInTheDocument()
    const registry = screen.getByRole("combobox", { name: "Registry" })
    for (const { registry_name: name } of releases) {
      expect(within(registry).getByRole("option", { name })).toBeInTheDocument()
    }
    // Both releases have the same name and version, but each must be installable.
    expect(screen.getAllByText("weather")).toHaveLength(releases.length)
    expect(screen.getAllByRole("button", { name: "Review installation" })).toHaveLength(releases.length)
    expect(screen.getByText("broken: timeout")).toBeInTheDocument()
    fireEvent.change(registry, { target: { value: "partners" } })
    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith(expect.stringContaining("registry=partners"), expect.anything()))
    await waitFor(() => expect(screen.queryByText("Canonical weather")).not.toBeInTheDocument())
    expect(screen.getByText("Partner weather")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Review installation" }))
    await waitFor(() => {
      const post = latestJsonRequest(fetchMock, "POST", "/api/v1/app/admin/plugin_installer/stage_release")
      expect(post.body).toMatchObject({ registry: "2" })
    })
  })

  it("shows localized load states and messages for isolated plugins", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          ...[
            ["broken", "failed", "SyntaxError: unexpected end-of-input"],
            ["future", "incompatible", "requires Syrus >= 9.0"],
            ["duplicate", "duplicate_name", "duplicate plugin name"],
            ["dependent", "skipped_dependency", "skipped because dependency broken failed to load"]
          ].map(([name, state, reason]) => ({
            name,
            display_name: name,
            disable_blockers: [],
            disableable: false,
            version: "1.0.0",
            enabled: false,
            description: `${name} plugin`,
            extension_points: [],
            health: { state, reasons: [reason] }
          }))
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText("Failed to load")).toBeInTheDocument()
    expect(screen.getByText("Incompatible")).toBeInTheDocument()
    expect(screen.getByText("Duplicate name")).toBeInTheDocument()
    expect(screen.getByText("Skipped — dependency failed")).toBeInTheDocument()
    expect(screen.getByText("SyntaxError: unexpected end-of-input")).toBeInTheDocument()
  })

  it("shows open plugin circuits on the health page", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        plugins: [
          {
            name: "parser",
            display_name: "Parser",
            disable_blockers: [],
            disableable: true,
            version: "1.0.0",
            enabled: true,
            description: "Parses output",
            extension_points: [],
            health: {
              state: "circuit_open",
              reasons: [],
              circuits: [
                {
                  extension_point: "ci_log_parser",
                  state: "open",
                  failure_count: 3,
                  opened_at: "2026-01-01T00:00:00Z",
                  retry_at: "2026-01-01T00:00:30Z"
                }
              ],
              failures: [
                {
                  extension_point: "ci_log_parser",
                  operation: "call",
                  exception_class: "RuntimeError",
                  message: "offline",
                  count: 3,
                  last_at: "2026-01-01T00:00:00Z"
                }
              ]
            }
          }
        ]
      })
    )

    renderRoute(<AdminPlugins />)

    expect(await screen.findByText("Circuit open")).toBeInTheDocument()
    expect(screen.getByText(/ci_log_parser circuit opened after 3 failures/)).toBeInTheDocument()
    expect(screen.getByText(/ci_log_parser.call failed 3 time\(s\): RuntimeError: offline/)).toBeInTheDocument()
  })
})

function renderRoute(children: ReactNode, initialEntry = "/admin/plugins") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[initialEntry]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

describe("AdminPluginDetail config form", () => {
  const basePlugin = {
    name: "ios",
    display_name: "iOS",
    disable_blockers: [],
    version: "1.0.0",
    enabled: true,
    disableable: true,
    default_enabled: true,
    category: "language",
    category_label: "Language",
    description: "iOS",
    extension_points: [],
    depends_on: [],
    dependents: [],
    config_schema: [
      { key: "zealot_base_url", label: "Zealot base URL", type: "string", description: "Where Zealot lives." },
      { key: "workers", label: "Workers", type: "integer" },
      { key: "exit_node", label: "Exit node", type: "boolean" },
      { key: "zealot_token_credential", label: "Zealot token", type: "credential" },
      { key: "auth_key", label: "Auth key", type: "secret_env", env_var: "IOS_AUTH_KEY" }
    ],
    config: {
      zealot_base_url: "https://apps.example.com",
      workers: 2,
      exit_node: false,
      zealot_token_credential: "gone-token",
      auth_key: { present: true }
    },
    credential_options: {
      zealot_token_credential: [
        { id: 7, name: "zealot-token", credential_type: "token", scope: "user", description: null },
        { id: 8, name: "other-token", credential_type: "token", scope: "user", description: null }
      ]
    },
    config_history: [
      {
        id: 1,
        occurred_at: "2026-12-24T10:00:00Z",
        actor: "Ada",
        source: "ui",
        changed_keys: ["workers"],
        old_values: { workers: 1 },
        new_values: { workers: 2 }
      }
    ]
  }

  function mockFetch(patchResponse?: Response) {
    return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (init?.method === "PATCH" && url.endsWith("/api/v1/app/admin/plugins/ios/config")) {
        return Promise.resolve(patchResponse ?? jsonResponse({ config_schema: [], config: {} }))
      }
      return Promise.resolve(jsonResponse({ plugin: basePlugin }))
    })
  }

  it("shows read-only values, secret_env state, missing credentials and the config history", async () => {
    mockFetch()
    renderDetailRoute("/admin/plugins/ios")

    expect(await screen.findByText("https://apps.example.com")).toBeInTheDocument()
    expect(screen.getByText("gone-token (missing)")).toBeInTheDocument()
    expect(screen.getByText(/IOS_AUTH_KEY/)).toBeInTheDocument()
    expect(screen.getByText("Config history")).toBeInTheDocument()
    expect(screen.getByText(/Ada via UI/)).toBeInTheDocument()
    expect(screen.getByText(/1 → 2/)).toBeInTheDocument()
  })

  it("edits typed fields, offers credentials in a dropdown, keeps secrets read-only, and saves", async () => {
    const fetchMock = mockFetch()
    renderDetailRoute("/admin/plugins/ios")

    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))

    expect(screen.queryByLabelText("Auth key")).not.toBeInTheDocument()
    const dropdown = screen.getByLabelText("Zealot token") as HTMLSelectElement
    expect(
      within(dropdown)
        .getAllByRole("option")
        .map((option) => option.textContent)
    ).toEqual(["No credential", "gone-token (missing)", "zealot-token (token)", "other-token (token)"])
    expect(dropdown.value).toBe("gone-token")
    expect(screen.getByLabelText("Workers")).toHaveAttribute("type", "number")

    fireEvent.change(screen.getByLabelText("Zealot base URL"), { target: { value: "https://new.example.com" } })
    fireEvent.change(screen.getByLabelText("Workers"), { target: { value: "5" } })
    fireEvent.click(screen.getByLabelText("Exit node"))
    fireEvent.change(dropdown, { target: { value: "zealot-token" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const patch = fetchMock.mock.calls.find(([, init]) => init?.method === "PATCH")
      expect(patch).toBeTruthy()
      expect(JSON.parse(String(patch![1]!.body))).toEqual({
        config: { zealot_base_url: "https://new.example.com", workers: "5", exit_node: true, zealot_token_credential: "zealot-token" }
      })
    })
    await waitFor(() => expect(screen.getByRole("button", { name: "Edit" })).toBeInTheDocument())
  })

  it("shows server validation errors per field and stays in edit mode", async () => {
    mockFetch(
      jsonResponse(
        {
          error: {
            code: "validation_failed",
            message: "not saved",
            issues: { workers: "must be a whole number", zealot_token_credential: "is not an active credential you can use" }
          }
        },
        422
      )
    )
    renderDetailRoute("/admin/plugins/ios")

    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    expect(await screen.findByText("must be a whole number")).toBeInTheDocument()
    expect(screen.getByText("is not an active credential you can use")).toBeInTheDocument()
    expect(screen.getByLabelText("Workers")).toHaveAttribute("aria-invalid", "true")
    expect(screen.getByRole("button", { name: "Save" })).toBeInTheDocument()
  })

  it("discards edits on cancel", async () => {
    mockFetch()
    renderDetailRoute("/admin/plugins/ios")

    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    fireEvent.change(screen.getByLabelText("Zealot base URL"), { target: { value: "changed" } })
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))

    expect(screen.getByText("https://apps.example.com")).toBeInTheDocument()
    expect(screen.queryByLabelText("Zealot base URL")).not.toBeInTheDocument()
  })
})

function renderDetailRoute(initialEntry = "/admin/plugins/terminal") {
  renderRoute(
    <Routes>
      <Route path="/admin/plugins/:name" element={<AdminPluginDetail />} />
    </Routes>,
    initialEntry
  )
}
