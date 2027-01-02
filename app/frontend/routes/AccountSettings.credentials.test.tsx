import { latestJsonRequest } from "../../../spec/support/jsonRequest"
import { jsonResponse } from "../testSupport"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { I18nextProvider } from "react-i18next"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "../i18n"
import type { CredentialsPayload } from "../api/credentials"
import { APP_EVENT_RECEIVED_EVENT } from "../lib/appEvents"
import { AccountProfileRoute, AgentSettingsRoute, CredentialsRoute } from "./AccountSettings"

function makePayload(
  overrides: {
    credential_status?: Partial<CredentialsPayload["credential_status"]>
    chat_providers?: string[]
    agent_providers?: string[]
    agent_provider_labels?: Record<string, string>
    chat_provider_labels?: Record<string, string>
    roles?: string[]
    admin?: boolean
    codex_auth_mode?: string
    provider_routing_rules?: CredentialsPayload["provider_routing_rules"]
    provider_routing_options?: CredentialsPayload["options"]["provider_routing_options"]
    provider_accounts?: CredentialsPayload["provider_accounts"]
  } = {}
): CredentialsPayload {
  return {
    user: {
      id: 1,
      email_address: "user@example.com",
      name: null,
      first_name: null,
      last_name: null,
      display_name: "user@example.com",
      handle: "user-example",
      profile_location: null,
      profile_company: null,
      profile_website: null,
      github_handle: null,
      profile_bio: null,
      avatar_url: null,
      admin: overrides.admin ?? false,
      role: "developer",
      agent_provider: "claude",
      chat_provider: null,
      codex_auth_mode: overrides.codex_auth_mode ?? "api_key",
      agent_max_turns: 200,
      recent_chats_group_size: 10,
      provider_availability_pause_thresholds: { agy: 10, claude: 10, codex: 10 },
      provider_availability_overrides: {},
      scheduling_paused: false,
      question_eagerness: null,
      question_answer_timeout_seconds: null,
      auto_approve_mode: "never",
      locale: "en"
    },
    credential_status: {
      github_token: true,
      claude_oauth_token: true,
      codex_api_key: true,
      codex_auth_json: false,
      muse_api_key: true,
      gemini_api_key: true,
      api_token: null,
      ...overrides.credential_status
    },
    github_rate_limit: null,
    provider_availability: {},
    provider_accounts: overrides.provider_accounts ?? [],
    provider_routing_rules: overrides.provider_routing_rules ?? [],
    options: {
      locales: ["en", "de", "la"],
      agent_providers: overrides.agent_providers ?? ["agy", "claude", "codex"],
      agent_provider_labels: overrides.agent_provider_labels ?? { claude: "Claude Code", codex: "Codex" },
      provider_account_credential_attributes: {
        claude: ["claude_oauth_token"],
        codex: ["codex_api_key", "codex_auth_json", "codex_auth_mode"],
        agy: ["gemini_api_key"]
      },
      chat_providers: overrides.chat_providers ?? [],
      chat_provider_labels: overrides.chat_provider_labels ?? { claude: "Claude Code", codex: "Codex" },
      roles: overrides.roles ?? ["developer", "product_owner"],
      codex_auth_modes: ["api_key", "chatgpt_login"],
      agent_max_turns: { min: 0, max: 1000 },
      recent_chats_group_size: { min: 1, max: 50 },
      clearable_credentials: [
        { value: "github_token", label: "GitHub token" },
        { value: "codex_api_key", label: "Codex API key" }
      ],
      auto_approve_modes: [{ value: "never", label: "Never", preview: "No auto-approval." }],
      provider_routing_options: overrides.provider_routing_options ?? { agent_providers: [], effort_levels: [] }
    }
  }
}

// Mirror the real server: the credentials show action never includes a
// mutation `message`, so the stateful mock strips it before serving GETs.
function withoutMessage(payload: CredentialsPayload): CredentialsPayload {
  const { message: _ignored, ...rest } = payload
  return rest
}

// Stateful router mirrors the three read slices composed by fetchCredentials.
function setupPayload(firstSuccessfulJobCompleted: boolean) {
  return {
    first_successful_job_completed: firstSuccessfulJobCompleted,
    next_step: null,
    credential_status: { github: true, github_pat: true, github_app: false, agent: true, active_agent_provider: "claude" }
  }
}

function mockRoutes(
  initialPayload: CredentialsPayload,
  routes: { clear?: () => Response; patch?: () => Response; test?: () => Response; setupComplete?: boolean } = {}
) {
  const state = { payload: initialPayload }
  const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    const method = init?.method ?? "GET"
    if (url.endsWith("/api/v1/app/setup")) return jsonResponse(setupPayload(routes.setupComplete ?? false))
    if (url.endsWith("/api/v1/app/credentials") && method === "GET") return jsonResponse(state.payload)
    if (url.endsWith("/api/v1/app/credentials/options") && method === "GET") return jsonResponse({ options: state.payload.options })
    if (url.endsWith("/api/v1/app/credentials/provider_routing_rules") && method === "GET") {
      return jsonResponse({ provider_routing_rules: state.payload.provider_routing_rules })
    }
    if (url.endsWith("/api/v1/app/credentials") && method === "PATCH") {
      const response = routes.patch?.() ?? jsonResponse(state.payload)
      state.payload = withoutMessage(JSON.parse(await response.clone().text()) as CredentialsPayload)
      return response
    }
    if (url.endsWith("/clear_credential")) {
      const response = routes.clear?.() ?? jsonResponse(state.payload)
      if (response.ok) state.payload = withoutMessage(JSON.parse(await response.clone().text()) as CredentialsPayload)
      return response
    }
    if (url.endsWith("/test_credential"))
      return (
        routes.test?.() ??
        jsonResponse({
          credential_test: { credential: "muse_api_key", ok: true, message: "Muse API key is valid.", details: {} },
          message: "Muse API key is valid."
        })
      )
    if (url.endsWith("/test_claude_cli"))
      return jsonResponse({ credential_test: { credential: "claude_oauth_token", ok: false, message: "Not yet.", details: {} } })
    if (url.endsWith("/codex_oauth_start")) return jsonResponse({ authorize_url: "https://auth.openai.com/oauth/authorize?state=abc", listener_started: true })
    if (url.endsWith("/codex_oauth_exchange"))
      return jsonResponse({
        credential_test: { credential: "codex_auth_json", ok: true, message: "Codex ChatGPT auth.json is valid.", details: {} },
        message: "Codex ChatGPT auth.json is valid."
      })
    throw new Error(`unexpected fetch: ${method} ${url}`)
  })
  return fetchSpy
}

function renderCredentials(path = "/credentials") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[path]}>
          <Routes>
            <Route path="/credentials" element={<CredentialsRoute />} />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
}

function renderAgentSettings() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const view = render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/settings/agent"]}>
          <Routes>
            <Route path="/settings/agent" element={<AgentSettingsRoute />} />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
  return { client, ...view }
}

function renderProfileSettings() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/profile"]}>
          <Routes>
            <Route path="/profile" element={<AccountProfileRoute />} />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
}

describe("CredentialsRoute (provider cards)", () => {
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("focuses only the chosen token operation and keeps revocation behind confirmation", async () => {
    const path = "/credentials?action=revokeToken&target=42"
    const previous = window.location.href
    window.history.replaceState(null, "", path)
    try {
      const fetch = mockRoutes(
        makePayload({
          credential_status: {
            api_tokens: [
              { id: null, name: "Default" },
              { id: 42, name: "Work" }
            ]
          }
        })
      )
      renderCredentials(path)
      const row = (await screen.findByText("Work")).closest("li")!
      const revoke = within(row).getByRole("button", { name: "Revoke" })
      expect(revoke).toHaveFocus()
      fireEvent.click(revoke)
      fireEvent.click(await screen.findByRole("button", { name: "Cancel" }))
      expect(fetch.mock.calls.some(([, options]) => options?.method === "DELETE")).toBe(false)
    } finally {
      window.history.replaceState(null, "", previous)
    }
  })

  it.each(["Claude", "Codex"])("opens the requested %s subscription without starting authorization", async (provider) => {
    const fetch = mockRoutes(makePayload({ agent_provider_labels: { claude: "Claude", codex: "Codex" } }), { setupComplete: true })
    renderCredentials("/credentials?action=connect" + provider)
    const dialog = await screen.findByRole("dialog", { name: "Add subscription" })
    expect(within(dialog).getByRole("button", { name: "Authorize with " + provider })).toBeVisible()
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(fetch.mock.calls.some(([url]) => String(url).endsWith("_oauth_start"))).toBe(false)
  })

  it("retries a fine-grained token with repository access and discards diagnostics", async () => {
    const fetch = mockRoutes(makePayload(), { setupComplete: true })
    const fallback = fetch.getMockImplementation()!
    fetch.mockImplementation(async (url, init) => {
      if (!String(url).endsWith("/test_github_token")) return fallback(url, init)
      const body = JSON.parse(String(init?.body))
      const ok = body.github_token === "private-test-value" && body.probe_repository === "owner/project"
      return jsonResponse({ credential_test: { ok, details: { needs_repository_probe: !ok }, message: "sensitive diagnostic" } })
    })
    renderCredentials("/credentials?action=testGithub")
    const input = await screen.findByLabelText("Test GitHub token")
    fireEvent.change(input, { target: { value: "private-test-value" } })
    const submit = screen.getByRole("button", { name: "Test GitHub token" })
    fireEvent.click(submit)
    const repository = await screen.findByPlaceholderText("owner/repo")
    expect(submit).toBeDisabled()
    fireEvent.change(repository, { target: { value: "owner/project" } })
    fireEvent.click(submit)
    expect(await screen.findByText("Test passed.")).toBeVisible()
    expect(input).toHaveValue("")
    expect(screen.queryByText("sensitive diagnostic")).toBeNull()
  })

  it.each(["clearCredential&target=github_token&action_revision=old", "testGemini"])("rejects an unavailable settings handoff %s", async (action) => {
    const payload = makePayload({ credential_status: { github_token: true } })
    payload.credential_actions = { revision: "fresh", clearable: ["github_token"], test_gemini: false }
    mockRoutes(payload, { setupComplete: true })
    renderCredentials("/credentials?action=" + action + "&action_account=1")
    expect(await screen.findByText(i18n.t("settings:accountActions.unavailable"))).toBeVisible()
  })

  it("withholds clearing when the selected credential has no display label", async () => {
    const payload = makePayload({ credential_status: { codex_api_key: true } })
    payload.options.clearable_credentials = [{ value: "github_token", label: "GitHub token" }]
    payload.credential_actions = { revision: "current", clearable: ["codex_api_key"], test_gemini: false }
    mockRoutes(payload, { setupComplete: true })
    renderCredentials("/credentials?action=clearCredential&target=codex_api_key&action_revision=current&action_account=1")
    expect(await screen.findByText(i18n.t("settings:accountActions.unavailable"))).toBeVisible()
    expect(document.body).not.toHaveTextContent("codex_api_key")
  })

  it("keeps the clear selection through cancellation and confirmation", async () => {
    const payload = makePayload({ credential_status: { codex_api_key: true } })
    payload.credential_actions = { revision: "current", clearable: ["codex_api_key"], test_gemini: false }
    const fetch = mockRoutes(payload, { setupComplete: true })
    const fallback = fetch.getMockImplementation()!
    const writes: unknown[] = []
    fetch.mockImplementation(async (url, init) => {
      if (!String(url).endsWith("/clear_credential")) return fallback(url, init)
      writes.push(JSON.parse(String(init?.body)))
      return jsonResponse({})
    })
    renderCredentials("/credentials?action=clearCredential&target=codex_api_key&action_revision=current&action_account=1")
    const clear = await screen.findByRole("button", { name: "Clear Codex API key" })
    fireEvent.click(clear)
    const dialog = await screen.findByRole("dialog", { name: "Clear Codex API key from your account?" })
    expect(document.body).not.toHaveTextContent("codex_api_key")
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(writes).toEqual([])
    fireEvent.click(clear)
    fireEvent.click(await screen.findByRole("button", { name: "Confirm" }))
    expect(await screen.findByText("Saved.")).toBeVisible()
    expect(writes).toEqual([{ credential: "codex_api_key", action_account: "1", action_revision: "current" }])
  })

  it("keeps pasted tokens in the dedicated test field and clears it after the probe", async () => {
    const fetch = mockRoutes(makePayload(), { setupComplete: true })
    const fallback = fetch.getMockImplementation()!
    fetch.mockImplementation(async (url, init) =>
      String(url).endsWith("/test_github_token") ? jsonResponse({ credential_test: { ok: true, message: "sensitive diagnostic" } }) : fallback(url, init)
    )
    renderCredentials("/credentials?action=testGithub")
    const input = await screen.findByLabelText("Test GitHub token")
    expect(input).toHaveAttribute("type", "password")
    fireEvent.change(input, { target: { value: "private-test-value" } })
    fireEvent.click(screen.getByRole("button", { name: "Test GitHub token" }))
    expect(await screen.findByText("Test passed.")).toBeVisible()
    expect(input).toHaveValue("")
    expect(screen.queryByText("sensitive diagnostic")).toBeNull()
    expect(latestJsonRequest(fetch, "POST", "/api/v1/app/credentials/test_github_token").body).toMatchObject({ github_token: "private-test-value" })
  })

  it("preserves unsaved agent settings when credentials refetch", async () => {
    mockRoutes(makePayload())
    const { client } = renderAgentSettings()

    const maxTurns = await screen.findByLabelText("Max turns")
    fireEvent.change(maxTurns, { target: { value: "321" } })
    const refetched = makePayload()
    refetched.user.agent_max_turns = 444
    client.setQueryData(["credentials"], refetched)

    await waitFor(() => expect(screen.getByLabelText("Max turns")).toHaveValue(321))
  })

  it("shows four independently controlled Claude subscriptions in Credentials", async () => {
    const accounts = Array.from({ length: 4 }, (_, index) => ({
      id: `account-${index + 1}`,
      provider_key: "claude",
      name: index === 1 ? "Work" : `Claude Code - Subscription ${index + 1}`,
      label: index === 1 ? "Work" : `Claude Code - Subscription ${index + 1}`,
      display_label: index === 1 ? "Work" : `Claude Code - Subscription ${index + 1}`,
      authentication_kind: "claude_oauth_token",
      enabled: index !== 2,
      position: index,
      weight: 1,
      proactive_pause_threshold: null,
      effective_proactive_pause_threshold: 10,
      max_concurrent_runs: null,
      effective_max_concurrent_runs: 3,
      removable: index !== 0,
      availability: {
        provider: "claude",
        label: "Claude",
        model: null,
        state: "available",
        open: false,
        usage_exhausted: false,
        retry_after: null,
        reason: null,
        message: "Available",
        usage: { remaining_percent: 75 }
      }
    }))
    mockRoutes(makePayload({ provider_accounts: accounts }), { setupComplete: true })
    renderCredentials()

    expect(await screen.findByText("Claude Code - Subscription 1")).toBeInTheDocument()
    for (const account of accounts) expect(screen.getByText(account.name)).toBeInTheDocument()
    expect(screen.getAllByRole("button", { name: "Advanced" })).toHaveLength(accounts.length)
    expect(screen.getAllByRole("button", { name: "Remove" })[0]).toBeDisabled()

    fireEvent.click(screen.getAllByRole("button", { name: "Advanced" })[0])
    expect(screen.getByLabelText("Routing weight")).toHaveValue(1)
    expect(screen.getByLabelText("Exhaustion threshold (%)")).toHaveValue(10)

    fireEvent.click(screen.getAllByRole("button", { name: "Rename" })[0])
    expect(screen.getByLabelText("Subscription name")).toHaveValue("Claude Code - Subscription 1")

    fireEvent.click(screen.getAllByRole("button", { name: "Reconnect / replace" })[0])
    const manualSummary = screen.getByText("Or enter credentials manually")
    fireEvent.click(manualSummary)
    const manualDetails = manualSummary.closest("details")!
    expect(within(manualDetails).getByRole("button", { name: "Reconnect / replace" })).toBeDisabled()
    expect(within(manualDetails).getByRole("button", { name: "Cancel" })).toBeInTheDocument()
  })

  it("points Agent Settings at the Credentials subscription manager", async () => {
    mockRoutes(makePayload())
    renderAgentSettings()

    const link = await screen.findByRole("link", { name: "Manage subscriptions" })
    expect(link).toHaveAttribute("href", "/credentials")
    expect(screen.queryByTestId("provider-accounts-panel")).not.toBeInTheDocument()
  })

  it("offers provider OAuth in the Add subscription dialog", async () => {
    mockRoutes(makePayload(), { setupComplete: true })
    renderCredentials()

    fireEvent.click(await screen.findByRole("button", { name: "Add subscription" }))
    expect(screen.getByRole("dialog")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Authorize with Claude Code" })).toBeInTheDocument()

    fireEvent.click(screen.getByText("Or enter credentials manually"))
    const dialog = screen.getByRole("dialog")
    expect(within(dialog).getByRole("button", { name: "Connect" })).toBeDisabled()
    expect(within(dialog).getByRole("button", { name: "Cancel" })).toBeInTheDocument()
    fireEvent.change(within(dialog).getByLabelText("Credential"), { target: { value: "setup-token" } })
    expect(within(dialog).getByRole("button", { name: "Connect" })).toBeEnabled()
  })

  it("always shows submit and cancel actions for a manual Codex account", async () => {
    mockRoutes(makePayload(), { setupComplete: true })
    renderCredentials()

    fireEvent.click(await screen.findByRole("button", { name: "Add subscription" }))
    fireEvent.change(screen.getByLabelText("Provider"), { target: { value: "codex" } })

    const dialog = screen.getByRole("dialog")
    expect(within(dialog).getByLabelText("Credential")).toBeInTheDocument()
    expect(within(dialog).getByRole("button", { name: "Connect" })).toBeDisabled()
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("renders one card per provider from the payload, without a global Save", async () => {
    mockRoutes(makePayload())
    renderCredentials()

    expect(await screen.findByTestId("credential-card-github")).toBeInTheDocument()
    expect(await screen.findByTestId("credential-card-claude")).toBeInTheDocument()
    expect(screen.getByTestId("credential-card-codex")).toBeInTheDocument()
    expect(screen.getByTestId("credential-card-muse")).toBeInTheDocument()
    expect(screen.getByTestId("credential-card-gemini")).toBeInTheDocument()
    expect(screen.getByTestId("credential-card-agy")).toBeInTheDocument()

    // Every card shows its connected state — no password field impersonating
    // a saved secret, and no page-wide Save button for the section. Gemini
    // and Agy both read the same gemini_api_key flag, so both show Connected.
    for (const card of screen.getAllByTestId(/^credential-card-/)) {
      expect(within(card).getByText("Connected")).toBeInTheDocument()
    }
    expect(screen.queryByRole("button", { name: "Save" })).not.toBeInTheDocument()
    // Onboarding stays the guided flow: no subscription manager yet.
    expect(screen.queryByTestId("provider-accounts-panel")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Add subscription" })).not.toBeInTheDocument()
  })

  it("never renders the subscription manager while the setup status is pending", async () => {
    const base = mockRoutes(makePayload())
    void base
    const spy = vi.mocked(window.fetch)
    const original = spy.getMockImplementation()!
    let release!: () => void
    const gate = new Promise<void>((resolve) => {
      release = resolve
    })
    spy.mockImplementation(async (input, init) => {
      if (String(input).endsWith("/api/v1/app/setup")) await gate
      return original(input, init)
    })
    renderCredentials()

    expect(await screen.findByTestId("credential-card-github")).toBeInTheDocument()
    expect(screen.queryByTestId("provider-accounts-panel")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Add subscription" })).not.toBeInTheDocument()

    release()
    expect(await screen.findByTestId("credential-card-claude")).toBeInTheDocument()
    expect(screen.queryByTestId("provider-accounts-panel")).not.toBeInTheDocument()
  })

  it("shows only GitHub and the subscription manager after onboarding completes", async () => {
    mockRoutes(makePayload(), { setupComplete: true })
    renderCredentials()

    expect(await screen.findByTestId("credential-card-github")).toBeInTheDocument()
    expect(await screen.findByRole("button", { name: "Add subscription" })).toBeInTheDocument()
    for (const provider of ["claude", "codex", "muse", "gemini", "agy"]) {
      expect(screen.queryByTestId(`credential-card-${provider}`)).not.toBeInTheDocument()
    }
  })

  it("shows user default routing rules on the credentials page", async () => {
    mockRoutes(
      makePayload({
        provider_routing_rules: [
          {
            id: 41,
            scope_type: "user",
            scope_id: 1,
            user_id: 1,
            repository_id: null,
            job_id: null,
            position: 1,
            task_key: "default",
            trigger: { type: "default" },
            conditions: {},
            action: {
              strategy: "fallback_order",
              name: "Visual user default",
              candidates: [{ provider: "codex" }]
            },
            candidates: [{ provider: "codex" }]
          }
        ],
        provider_routing_options: {
          agent_providers: [{ value: "codex", label: "Codex", configured: true, models: [] }],
          effort_levels: []
        }
      })
    )
    renderCredentials()

    expect(await screen.findByRole("heading", { name: "My default routing" })).toBeInTheDocument()
    expect(screen.getByText("Visual user default")).toBeInTheDocument()
  })

  it("renders a card error inside the failing card, not as a page-top banner stack", async () => {
    mockRoutes(makePayload(), { clear: () => jsonResponse({ error: { message: "Gemini clear exploded." } }, 422) })
    renderCredentials()

    const geminiCard = await screen.findByTestId("credential-card-gemini")
    fireEvent.click(within(geminiCard).getByRole("button", { name: "Clear" }))

    const alert = await within(geminiCard).findByRole("alert")
    expect(alert).toHaveTextContent("Gemini clear exploded.")
    // The other cards stay clean.
    expect(within(screen.getByTestId("credential-card-github")).queryByRole("alert")).not.toBeInTheDocument()
  })

  it("updates card state from the clear response payload (Connected → Not set)", async () => {
    const cleared = makePayload({ credential_status: { gemini_api_key: false } })
    mockRoutes(makePayload(), { clear: () => jsonResponse({ ...cleared, message: "Gemini API key cleared." }) })
    renderCredentials()

    const geminiCard = await screen.findByTestId("credential-card-gemini")
    expect(within(geminiCard).getByText("Connected")).toBeInTheDocument()

    fireEvent.click(within(geminiCard).getByRole("button", { name: "Clear" }))

    await waitFor(() => expect(within(screen.getByTestId("credential-card-gemini")).getByText("Not set")).toBeInTheDocument())
    expect(within(screen.getByTestId("credential-card-gemini")).getByRole("button", { name: "Set up key" })).toBeInTheDocument()
  })

  it("saves and tests the Muse key through card actions", async () => {
    const unset = makePayload({ credential_status: { muse_api_key: false } })
    const saved = makePayload({ credential_status: { muse_api_key: true } })
    const fetchSpy = mockRoutes(unset, { patch: () => jsonResponse({ ...saved, message: "Credentials updated." }) })
    renderCredentials()

    const museCard = await screen.findByTestId("credential-card-muse")
    fireEvent.change(within(museCard).getByLabelText("Muse API key"), { target: { value: "muse-secret" } })
    fireEvent.click(within(museCard).getByRole("button", { name: "Save" }))

    await waitFor(() => expect(within(screen.getByTestId("credential-card-muse")).getByText("Connected")).toBeInTheDocument())
    expect(await screen.findByText("Muse API key saved.")).toBeInTheDocument()
    expect(latestJsonRequest(fetchSpy, "PATCH", "/api/v1/app/credentials").body).toMatchObject({ user: { muse_api_key: "muse-secret" } })

    fireEvent.click(within(screen.getByTestId("credential-card-muse")).getByRole("button", { name: "Test" }))

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "POST", "/api/v1/app/credentials/test_credential").body).toMatchObject({ credential: "muse_api_key" })
    })
    expect(within(screen.getByTestId("credential-card-muse")).getByText("Muse API key is valid.")).toBeInTheDocument()
  })

  it("points at the Meta dashboard and discloses the Keychain fallback on the Muse card", async () => {
    mockRoutes(makePayload({ credential_status: { muse_api_key: false } }))
    renderCredentials()

    const museCard = await screen.findByTestId("credential-card-muse")
    expect(within(museCard).getByLabelText("Muse API key")).toHaveAttribute("placeholder", "LLM|…")
    expect(within(museCard).getByRole("link", { name: "ai.developer.meta.com" })).toBeInTheDocument()
    expect(within(museCard).queryByTestId("muse-api-key-help")).not.toBeInTheDocument()

    fireEvent.click(within(museCard).getByRole("button", { name: "Where to find your Muse API key" }))

    expect(within(screen.getByTestId("credential-card-muse")).getByTestId("muse-api-key-help")).toHaveTextContent("ai.meta.dev.credentials")
  })

  it("stops calling a saved Muse key Connected once its probe fails", async () => {
    mockRoutes(makePayload({ credential_status: { muse_api_key: true } }), {
      test: () =>
        jsonResponse({
          credential_test: { credential: "muse_api_key", ok: false, message: "Muse probe failed: stopped after no output.", details: {} }
        })
    })
    renderCredentials()

    const museCard = await screen.findByTestId("credential-card-muse")
    expect(within(museCard).getByText("Connected")).toBeInTheDocument()

    fireEvent.click(within(museCard).getByRole("button", { name: "Test" }))

    await waitFor(() => {
      expect(within(screen.getByTestId("credential-card-muse")).getByText("Check failed")).toBeInTheDocument()
    })
    expect(within(screen.getByTestId("credential-card-muse")).queryByText("Connected")).not.toBeInTheDocument()
  })

  it("saves the chat provider immediately per-change through a partial PATCH", async () => {
    const fetchSpy = mockRoutes(makePayload({ chat_providers: ["agy", "claude", "codex"] }))
    renderCredentials()

    const select = await screen.findByLabelText("Chat provider")
    fireEvent.change(select, { target: { value: "agy" } })

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find(([url, init]) => String(url).endsWith("/api/v1/app/credentials") && init?.method === "PATCH")
      expect(patchCall).toBeTruthy()
      expect(JSON.parse(patchCall?.[1]?.body as string)).toEqual({ user: { chat_provider: "agy" } })
    })
  })

  it("cross-links the chat provider panel to the separate agent settings page", async () => {
    mockRoutes(makePayload({ chat_providers: ["agy", "claude", "codex"] }))
    renderCredentials()

    await screen.findByLabelText("Chat provider")
    expect(screen.getByRole("link", { name: "Agent Settings" })).toHaveAttribute("href", "/settings/agent")
  })

  it("keeps the card's specific notice — the payload's generic message must not overwrite it", async () => {
    const updated = { ...makePayload({ chat_providers: ["agy", "claude", "codex"] }), message: "Credentials updated." }
    mockRoutes(makePayload({ chat_providers: ["agy", "claude", "codex"] }), { patch: () => jsonResponse(updated) })
    renderCredentials()

    const select = await screen.findByLabelText("Chat provider")
    fireEvent.change(select, { target: { value: "agy" } })

    expect(await screen.findByText("Chat provider saved.")).toBeInTheDocument()
    // The PATCH response's generic "Credentials updated." is stripped before
    // the snapshot is cached, so the payload-message effect stays silent and
    // the specific toast survives.
    await waitFor(() => expect(screen.queryByText("Credentials updated.")).not.toBeInTheDocument())
    expect(screen.getByText("Chat provider saved.")).toBeInTheDocument()
  })

  it("keeps the Codex OAuth callback subscription alive across an auth-mode flip", async () => {
    const chatgpt = makePayload({ codex_auth_mode: "chatgpt_login" })
    const apiKeyMode = makePayload({ codex_auth_mode: "api_key" })
    const fetchSpy = mockRoutes(chatgpt, { patch: () => jsonResponse(apiKeyMode) })
    renderCredentials()

    // ChatGPT mode with no auth.json saved → the authorize flow is visible.
    const codexCard = await screen.findByTestId("credential-card-codex")
    fireEvent.click(within(codexCard).getByRole("button", { name: "Authorize with ChatGPT" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credentials/codex_oauth_start", expect.objectContaining({ method: "POST" })))

    // Flip the auth mode mid-authorization: the ChatGPT section unmounts,
    // but the card-level app-event listener must survive.
    fireEvent.change(within(codexCard).getByLabelText("Codex authentication"), { target: { value: "api_key" } })
    await waitFor(() => expect(within(screen.getByTestId("credential-card-codex")).getByText("A Codex API key is saved.")).toBeInTheDocument())
    expect(within(screen.getByTestId("credential-card-codex")).queryByRole("button", { name: "Authorize with ChatGPT" })).not.toBeInTheDocument()

    // The provider callback arrives late — it must still auto-exchange.
    window.dispatchEvent(
      new CustomEvent(APP_EVENT_RECEIVED_EVENT, {
        detail: { type: "codex_oauth.callback", payload: { code: "auto-code" } }
      })
    )

    await waitFor(() => {
      expect(latestJsonRequest(fetchSpy, "POST", "/api/v1/app/credentials/codex_oauth_exchange").body).toMatchObject({ code: "auto-code" })
    })
  })

  it("keeps the admin API token panel on the page", async () => {
    mockRoutes(makePayload({ admin: true, credential_status: { api_token: true } }))
    renderCredentials()

    expect(await screen.findByText("API tokens")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Rotate token" })).toBeInTheDocument()
  })

  it("shows depleted Claude usage on the agent settings panel", async () => {
    vi.useFakeTimers({ toFake: ["Date"] })
    vi.setSystemTime(new Date("2026-08-29T11:00:00Z"))
    mockRoutes({
      ...makePayload({ agent_providers: ["agy", "claude", "codex"] }),
      provider_availability: {
        claude: {
          provider: "claude",
          label: "Claude Code",
          model: null,
          state: "exhausted",
          open: true,
          usage_exhausted: true,
          retry_after: "2026-08-29T12:00:00Z",
          reason: "Provider usage limit exhausted (usage probe).",
          message: "Claude Code usage limit reached. This item uses Claude Code until usage resets.",
          usage: {
            status: "exhausted",
            observed_at: "2026-08-29T11:00:00Z",
            remaining_percent: 0,
            evidence: {
              status: "exhausted",
              source: "usage_probe",
              observed_at: "2026-08-29T11:00:00Z",
              provider: "claude"
            },
            windows: {
              five_hour: {
                label: "5h",
                remaining_percent: 0,
                reset_at: "2026-08-29T13:30:00Z"
              },
              weekly: {
                label: "weekly",
                remaining_percent: 47,
                reset_at: "2026-09-01T12:00:00Z"
              }
            }
          }
        },
        codex: {
          provider: "codex",
          label: "Codex",
          model: null,
          state: "available",
          open: false,
          usage_exhausted: false,
          retry_after: null,
          reason: null,
          message: "Codex available.",
          usage: {
            status: "ok",
            observed_at: "2026-08-29T11:00:00Z",
            remaining_percent: 42,
            windows: {
              five_hour: {
                label: "5h",
                remaining_percent: 42,
                reset_at: "2026-08-30T12:00:00Z"
              }
            }
          }
        },
        agy: {
          provider: "agy",
          label: "Antigravity",
          model: null,
          state: "available",
          open: false,
          usage_exhausted: false,
          retry_after: null,
          reason: null,
          message: "Antigravity available.",
          usage: {
            status: "warning",
            observed_at: "2026-08-29T11:00:00Z",
            evidence: {
              status: "warning",
              source: "usage_probe",
              observed_at: "2026-08-29T11:00:00Z",
              provider: "agy",
              details: {
                snapshot: {
                  primary: {
                    label: "daily",
                    reset_at: "2026-08-29T12:45:00Z"
                  }
                }
              }
            }
          }
        }
      }
    })
    renderAgentSettings()

    const claudeInput = await screen.findByLabelText("Claude Code pause threshold (%)")
    const claudePanel = claudeInput.closest(".grid")
    expect(claudePanel).not.toBeNull()
    expect(within(claudePanel as HTMLElement).getByText(/Claude Code usage limit reached/)).toBeInTheDocument()
    const resetLabel = within(claudePanel as HTMLElement).getByText("Resets in 2 hours, 30 minutes.")
    expect(resetLabel).toHaveAttribute("title", expect.stringContaining("2026"))
    expect(within(claudePanel as HTMLElement).queryByText("No usage percentage recorded.")).not.toBeInTheDocument()

    const codexInput = screen.getByLabelText("Codex pause threshold (%)")
    const codexPanel = codexInput.closest(".grid")
    expect(codexPanel).not.toBeNull()
    expect(within(codexPanel as HTMLElement).getByText(/42% remaining\./)).toBeInTheDocument()
    expect(within(codexPanel as HTMLElement).getByText("Resets in 1 day, 1 hour.")).toHaveAttribute("title", expect.stringContaining("2026"))

    const agyInput = screen.getByLabelText("Antigravity pause threshold (%)")
    const agyPanel = agyInput.closest(".grid")
    expect(agyPanel).not.toBeNull()
    expect(within(agyPanel as HTMLElement).getByText(/No usage percentage recorded\./)).toBeInTheDocument()
    expect(within(agyPanel as HTMLElement).getByText("Resets in 1 hour, 45 minutes.")).toHaveAttribute("title", expect.stringContaining("2026"))
  })

  it("localizes role options while preserving a readable fallback for unknown roles", async () => {
    await i18n.changeLanguage("de")
    try {
      mockRoutes(makePayload({ roles: ["developer", "product_owner", "release_manager"] }))
      renderProfileSettings()

      const role = await screen.findByLabelText("Rolle")
      expect(within(role).getByRole("option", { name: "Entwickler" })).toBeInTheDocument()
      expect(within(role).getByRole("option", { name: "Produktverantwortlicher" })).toBeInTheDocument()
      expect(within(role).getByRole("option", { name: "Release Manager" })).toBeInTheDocument()
    } finally {
      await i18n.changeLanguage("en")
    }
  })

  it("localizes provider reset durations and absolute timestamps", async () => {
    vi.useFakeTimers({ toFake: ["Date"] })
    vi.setSystemTime(new Date("2026-08-29T11:00:00Z"))
    await i18n.changeLanguage("de")
    try {
      mockRoutes({
        ...makePayload({ agent_providers: ["claude"] }),
        provider_availability: {
          claude: {
            provider: "claude",
            label: "Claude Code",
            model: null,
            state: "available",
            open: false,
            usage_exhausted: false,
            retry_after: null,
            reason: null,
            message: "Claude Code available.",
            usage: {
              status: "ok",
              observed_at: "2026-08-29T11:00:00Z",
              remaining_percent: 42,
              windows: { five_hour: { label: "5h", remaining_percent: 42, reset_at: "2026-08-30T12:00:00Z" } }
            }
          }
        }
      })
      renderAgentSettings()

      const reset = await screen.findByText("Wird in 1 Tag, 1 Stunde zurückgesetzt.")
      expect(reset).toHaveAttribute("title", new Date("2026-08-30T12:00:00Z").toLocaleString("de"))
    } finally {
      await i18n.changeLanguage("en")
    }
  })

  it("shows each Claude usage window's own remaining percent and reset separately, never blended", async () => {
    vi.useFakeTimers({ toFake: ["Date"] })
    vi.setSystemTime(new Date("2026-08-29T11:00:00Z"))
    mockRoutes({
      ...makePayload({ agent_providers: ["claude"] }),
      provider_availability: {
        claude: {
          provider: "claude",
          label: "Claude Code",
          model: null,
          state: "rate_limited",
          open: false,
          usage_exhausted: false,
          retry_after: null,
          reason: null,
          message: "Claude Code available.",
          usage: {
            status: "warning",
            observed_at: "2026-08-29T11:00:00Z",
            remaining_percent: 15,
            windows: {
              five_hour: {
                label: "5h",
                remaining_percent: 93,
                reset_at: "2026-08-29T11:37:00Z"
              },
              weekly: {
                label: "weekly",
                remaining_percent: 15,
                reset_at: "2026-08-30T01:00:00Z"
              }
            }
          }
        }
      }
    })
    renderAgentSettings()

    const claudeInput = await screen.findByLabelText("Claude Code pause threshold (%)")
    const claudePanel = claudeInput.closest(".grid") as HTMLElement
    expect(claudePanel).not.toBeNull()

    // The 5h window still has most of its budget left and resets soon.
    const fiveHourReset = within(claudePanel).getByText("Resets in 37 minutes.")
    expect(fiveHourReset).toHaveAttribute("title", expect.stringContaining("2026"))
    const fiveHourLine = fiveHourReset.closest("p")
    expect(fiveHourLine).toHaveTextContent("5h: 93% remaining. Resets in 37 minutes.")

    // The weekly window is nearly exhausted and resets much later.
    const weeklyReset = within(claudePanel).getByText("Resets in 14 hours.")
    expect(weeklyReset).toHaveAttribute("title", expect.stringContaining("2026"))
    const weeklyLine = weeklyReset.closest("p")
    expect(weeklyLine).toHaveTextContent("weekly: 15% remaining. Resets in 14 hours.")

    // Neither window's percent may be paired with the other window's reset.
    expect(fiveHourLine).not.toHaveTextContent("14 hours")
    expect(fiveHourLine).not.toHaveTextContent("15% remaining")
    expect(weeklyLine).not.toHaveTextContent("37 minutes")
    expect(weeklyLine).not.toHaveTextContent("93% remaining")

    // The old blended single-line stat must not appear at all.
    expect(within(claudePanel).queryByText(/^15% remaining\.$/)).not.toBeInTheDocument()
  })

  it("cross-links the default agent provider field to the separate chat provider page", async () => {
    mockRoutes(makePayload())
    renderAgentSettings()

    await screen.findByLabelText("Agent provider")
    expect(screen.getByRole("link", { name: "Credentials" })).toHaveAttribute("href", "/credentials")
  })

  it("uses plugin display names for Muse availability controls", async () => {
    mockRoutes(
      makePayload({
        agent_providers: ["claude", "codex", "muse"],
        agent_provider_labels: { claude: "Claude Code", codex: "Codex", muse: "Muse Code" },
        credential_status: { muse_api_key: true }
      })
    )
    renderAgentSettings()

    expect(await screen.findByLabelText("Muse Code pause threshold (%)")).toBeInTheDocument()
  })
})

describe("CredentialsRoute (subscription manager)", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  const subscription = (id: string, name: string) => ({
    id,
    provider_key: "claude",
    name,
    label: name,
    display_label: name,
    authentication_kind: "claude_oauth_token",
    enabled: true,
    position: 0,
    weight: 1,
    proactive_pause_threshold: null,
    effective_proactive_pause_threshold: 10,
    max_concurrent_runs: null as number | null,
    effective_max_concurrent_runs: 3,
    removable: true,
    availability: {
      provider: "claude",
      label: "Claude",
      model: null,
      state: "available",
      open: false,
      usage_exhausted: false,
      retry_after: null,
      reason: null,
      message: "Available"
    }
  })

  function interceptProviderAccounts(handler: (url: string, init?: RequestInit) => Response | null) {
    const base = vi.mocked(window.fetch).getMockImplementation()!
    vi.mocked(window.fetch).mockImplementation(async (input, init) => handler(String(input), init) ?? base(input, init))
  }

  it("renames a subscription and shows the new name", async () => {
    mockRoutes(makePayload({ provider_accounts: [subscription("a1", "Claude - thomas@example.com"), subscription("a2", "Claude - Subscription 2")] }), {
      setupComplete: true
    })
    const bodies: unknown[] = []
    interceptProviderAccounts((url, init) => {
      if (!url.endsWith("/api/v1/app/provider_accounts/a1") || init?.method !== "PATCH") return null
      bodies.push(JSON.parse(String(init.body)))
      return jsonResponse({ provider_account: subscription("a1", "Personal"), message: "Provider account updated." })
    })
    renderCredentials()

    expect(await screen.findByText("Claude - thomas@example.com")).toBeInTheDocument()
    expect(screen.getByText("Claude - Subscription 2")).toBeInTheDocument()
    fireEvent.click(screen.getAllByRole("button", { name: "Rename" })[0])
    fireEvent.change(screen.getByLabelText("Subscription name"), { target: { value: "Personal" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    expect(await screen.findByText("Personal")).toBeInTheDocument()
    expect(bodies).toEqual([{ label: "Personal" }])
  })

  it("sets and clears a subscription's own agent-run cap", async () => {
    mockRoutes(makePayload({ provider_accounts: [subscription("a1", "Claude - Subscription 1")] }), { setupComplete: true })
    const bodies: unknown[] = []
    interceptProviderAccounts((url, init) => {
      if (!url.endsWith("/api/v1/app/provider_accounts/a1") || init?.method !== "PATCH") return null
      bodies.push(JSON.parse(String(init.body)))
      return jsonResponse({ provider_account: subscription("a1", "Claude - Subscription 1"), message: "Provider account updated." })
    })
    renderCredentials()

    fireEvent.click(await screen.findByRole("button", { name: "Advanced" }))
    const input = screen.getByLabelText("Max concurrent agent runs")
    expect(input).toHaveValue(null)
    expect(input).toHaveAttribute("placeholder", "3")

    fireEvent.change(input, { target: { value: "2" } })
    fireEvent.blur(input)
    await waitFor(() => expect(bodies).toEqual([{ max_concurrent_runs: 2 }]))

    fireEvent.change(input, { target: { value: "" } })
    fireEvent.blur(input)
    await waitFor(() => expect(bodies).toEqual([{ max_concurrent_runs: 2 }, { max_concurrent_runs: null }]))
  })

  it("creates a manual subscription from the dialog without requiring a name", async () => {
    mockRoutes(makePayload({ provider_accounts: [subscription("a1", "Claude - Subscription 1")] }), { setupComplete: true })
    const bodies: Record<string, unknown>[] = []
    interceptProviderAccounts((url, init) => {
      if (!url.endsWith("/api/v1/app/provider_accounts") || init?.method !== "POST") return null
      bodies.push(JSON.parse(String(init.body)))
      return jsonResponse({ provider_account: subscription("a2", "Claude - Subscription 2"), message: "Provider account connected." })
    })
    renderCredentials()

    fireEvent.click(await screen.findByRole("button", { name: "Add subscription" }))
    const dialog = screen.getByRole("dialog")
    fireEvent.click(within(dialog).getByText("Or enter credentials manually"))
    fireEvent.change(within(dialog).getByLabelText("Credential"), { target: { value: "setup-token" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Connect" }))

    expect(await screen.findByText("Claude - Subscription 2")).toBeInTheDocument()
    expect(screen.getByText("Claude - Subscription 1")).toBeInTheDocument()
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expect(bodies[0]).toMatchObject({ provider_key: "claude", label: "" })
  })
})
