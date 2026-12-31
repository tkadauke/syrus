import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider, useQuery, useQueryClient } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest"
import type { BootstrapPayload } from "../api/bootstrap"
import type { FullSetupStatusPayload } from "../api/setup"
import { OnboardingRoute } from "../routes/Onboarding"
import { ConfigureAgentModal } from "./ConfigureAgentModal"
import { pluginAgentProviderConnectPanelProviders, type AgentProviderConnectPanelProps } from "../pluginAgentProviderConnectPanels"
import { jsonResponse } from "../testSupport"

// Keep the host's connection flow real and substitute the plugin-owned authentication UI.
vi.mock("../pluginAgentProviderConnectPanels", async (importOriginal) => {
  const registry = await importOriginal<typeof import("../pluginAgentProviderConnectPanels")>()
  const panels = new Map<string, React.ComponentType<AgentProviderConnectPanelProps>>()
  return {
    ...registry,
    pluginAgentProviderConnectPanelComponentFor(provider: string) {
      if (!panels.has(provider)) {
        panels.set(provider, function TestProvider({ onConnected, deferBootstrapRefresh }) {
          const client = useQueryClient()
          return (
            <>
              <input aria-label={"Authorization code (" + provider + ")"} />
              <button
                type="button"
                onClick={() => {
                  if (!deferBootstrapRefresh) void client.invalidateQueries({ queryKey: ["bootstrap"] })
                  onConnected({})
                }}
              >
                Simulate connect ({provider})
              </button>
            </>
          )
        })
      }
      return panels.get(provider)
    }
  }
})

beforeAll(async () => {
  await import("../builtInPluginContributions")
})

function renderModal(props: { onClose?: () => void; onSaved?: () => void } = {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return {
    client,
    ...render(
      <QueryClientProvider client={client}>
        <ConfigureAgentModal onClose={props.onClose ?? (() => {})} onSaved={props.onSaved} />
      </QueryClientProvider>
    )
  }
}

type OnboardingBootstrap = BootstrapPayload & { setup_status: FullSetupStatusPayload }

function renderOnboardingConnection(loadBootstrap: () => Promise<OnboardingBootstrap>, initialBootstrap: OnboardingBootstrap) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(["setup"], initialBootstrap.setup_status)

  function Harness() {
    const bootstrap = useQuery({ queryKey: ["bootstrap"], queryFn: loadBootstrap, initialData: initialBootstrap })
    return (
      <MemoryRouter>
        <OnboardingRoute bootstrap={bootstrap.data} />
        <ConfigureAgentModal onClose={() => {}} />
      </MemoryRouter>
    )
  }

  return render(
    <QueryClientProvider client={client}>
      <Harness />
    </QueryClientProvider>
  )
}

function onboardingBootstrap(provider: string, agentConfigured: boolean, providerLabel: string): OnboardingBootstrap {
  return {
    current_user: {
      id: 1,
      email_address: "operator@example.com",
      display_name: "Operator",
      admin: true,
      agent_provider: provider
    },
    setup_status: {
      first_epic_landed: false,
      onboarding_chat_started: false,
      credential_status: {
        github: true,
        github_pat: true,
        github_app: true,
        agent: agentConfigured,
        active_agent_provider: provider,
        active_agent_provider_label: providerLabel
      },
      repository_configured: false,
      first_epic_created: false,
      first_epic_started: false,
      counts: { repositories: 0 }
    }
  } as unknown as OnboardingBootstrap
}

describe("ConfigureAgentModal", () => {
  let setup: FullSetupStatusPayload
  let connections: string[]
  let connect: (provider: string) => Promise<Response>

  beforeEach(() => {
    setup = onboardingBootstrap("claude", false, "Claude Code").setup_status
    connections = []
    connect = async () => jsonResponse({})
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/setup") return jsonResponse(setup)
      if (url !== "/api/v1/app/credentials/connect_onboarding_provider" || init?.method !== "POST") return jsonResponse({})
      const { provider } = JSON.parse(String(init.body))
      connections.push(provider)
      return connect(provider)
    })
  })
  afterEach(() => vi.restoreAllMocks())

  it("offers every registered provider in display order", () => {
    renderModal()
    const tabs = screen.getAllByRole("tab")
    const providers = pluginAgentProviderConnectPanelProviders()
    expect(tabs).toHaveLength(providers.length)
    for (const [index, provider] of providers.entries()) {
      expect(tabs[index]).toBeEnabled()
      fireEvent.click(tabs[index])
      expect(screen.getByRole("textbox", { name: "Authorization code (" + provider + ")" })).toBeVisible()
    }
    const bundled = ["Claude", "Codex", "Antigravity", "Muse"]
    expect(tabs.map((tab) => tab.textContent).filter((label) => bundled.includes(label ?? ""))).toEqual(bundled)
    expect(screen.queryByRole("tab", { name: "Gemini" })).not.toBeInTheDocument()
    expect(screen.queryByText(/Soon/)).not.toBeInTheDocument()
  })

  it("defaults to the Claude tab and shows only the active provider's connect panel", () => {
    renderModal()

    expect(screen.getByRole("tab", { name: "Claude" })).toHaveAttribute("aria-selected", "true")
    expect(screen.getByLabelText("Authorization code (claude)")).toBeVisible()

    fireEvent.click(screen.getByRole("tab", { name: "Codex" }))

    expect(screen.getByRole("tab", { name: "Codex" })).toHaveAttribute("aria-selected", "true")
    expect(screen.getByRole("tab", { name: "Claude" })).toHaveAttribute("aria-selected", "false")
    expect(screen.getByLabelText("Authorization code (codex)")).toBeVisible()
    expect(screen.getByLabelText("Authorization code (claude)")).not.toBeVisible()
  })

  it("never mounts a provider's connect panel until its tab has been opened", () => {
    renderModal()

    for (const provider of pluginAgentProviderConnectPanelProviders()) {
      const panel = screen.queryByLabelText("Authorization code (" + provider + ")")
      if (provider === "claude") expect(panel).toBeVisible()
      else expect(panel).not.toBeInTheDocument()
    }
  })

  it("preserves in-progress authorization codes across provider switches", () => {
    renderModal()
    fireEvent.change(screen.getByLabelText("Authorization code (claude)"), { target: { value: "first code" } })
    fireEvent.click(screen.getByRole("tab", { name: "Codex" }))
    fireEvent.change(screen.getByLabelText("Authorization code (codex)"), { target: { value: "second code" } })
    fireEvent.click(screen.getByRole("tab", { name: "Antigravity" }))
    fireEvent.click(screen.getByRole("tab", { name: "Claude" }))

    expect(screen.getByLabelText("Authorization code (claude)")).toHaveValue("first code")
    expect(screen.getByLabelText("Authorization code (claude)")).toBeVisible()
    expect(screen.getByLabelText("Authorization code (codex)")).toHaveValue("second code")
    expect(screen.getByLabelText("Authorization code (codex)")).not.toBeVisible()
  })

  it("completes connection and refreshes credentials and bootstrap only after onboarding connect succeeds", async () => {
    let resolveConnect!: (response: Response) => void
    connect = () =>
      new Promise((resolve) => {
        resolveConnect = resolve
      })
    const onSaved = vi.fn()
    const { client } = renderModal({ onSaved })
    const keys = ["credentials", "me", "setup", "credential-options", "bootstrap"]
    for (const key of keys) client.setQueryData([key], {})

    fireEvent.click(screen.getByRole("tab", { name: "Antigravity" }))
    fireEvent.click(screen.getByRole("button", { name: "Simulate connect (agy)" }))

    await waitFor(() => expect(connections).toEqual(["agy"]))
    expect(onSaved).not.toHaveBeenCalled()
    for (const key of keys) expect(client.getQueryState([key])?.isInvalidated, key).toBe(false)

    resolveConnect(jsonResponse({}))

    await waitFor(() => expect(onSaved).toHaveBeenCalledTimes(1))
    for (const key of keys) expect(client.getQueryState([key])?.isInvalidated, key).toBe(true)
  })

  it("keeps the connected provider complete after bootstrap refetch and a fresh onboarding mount", async () => {
    let serverBootstrap = onboardingBootstrap("claude", false, "Claude Code")
    const loadBootstrap = vi.fn(() => Promise.resolve(serverBootstrap))
    connect = async (provider) => {
      serverBootstrap = onboardingBootstrap(provider, true, "Muse Code")
      setup = serverBootstrap.setup_status
      return jsonResponse({})
    }
    const firstMount = renderOnboardingConnection(loadBootstrap, serverBootstrap)
    expect(await screen.findByRole("button", { name: "Configure agent" })).toBeInTheDocument()
    fireEvent.click(screen.getByRole("tab", { name: "Muse" }))
    fireEvent.click(screen.getByRole("button", { name: "Simulate connect (muse)" }))

    expect(await screen.findByText("Muse Code is ready for runs.")).toBeVisible()
    expect(connections).toContain("muse")

    firstMount.unmount()
    renderOnboardingConnection(loadBootstrap, serverBootstrap)

    expect(await screen.findByText("Muse Code is ready for runs.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Edit agent settings" })).toBeInTheDocument()
  })

  it("scopes the auto-enable call to whichever provider tab was connected", async () => {
    renderModal()

    fireEvent.click(screen.getByRole("tab", { name: "Muse" }))
    fireEvent.click(screen.getByRole("button", { name: "Simulate connect (muse)" }))

    await waitFor(() => expect(connections).toContain("muse"))
    expect(connections).not.toContain("claude")
  })

  it("surfaces a warning and does not complete onboarding when the onboarding connect call fails", async () => {
    connect = async () => jsonResponse({ error: { code: "forbidden" } }, 403)
    const onSaved = vi.fn()
    renderModal({ onSaved })

    fireEvent.click(screen.getByRole("button", { name: "Simulate connect (claude)" }))

    await waitFor(() => expect(connections).toContain("claude"))
    await waitFor(() => expect(screen.getByText(/couldn't enable this provider automatically/)).toBeInTheDocument())
    expect(onSaved).not.toHaveBeenCalled()
  })

  it("clears a stale auto-enable warning when switching tabs", async () => {
    connect = async () => jsonResponse({ error: { code: "forbidden" } }, 403)
    renderModal()

    fireEvent.click(screen.getByRole("button", { name: "Simulate connect (claude)" }))
    await waitFor(() => expect(screen.getByText(/couldn't enable this provider automatically/)).toBeInTheDocument())

    fireEvent.click(screen.getByRole("tab", { name: "Codex" }))

    expect(screen.queryByText(/couldn't enable this provider automatically/)).not.toBeInTheDocument()
  })
})
