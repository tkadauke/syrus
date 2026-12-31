import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { I18nextProvider } from "react-i18next"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "../i18n"
import { jsonResponse } from "../testSupport"
import type { CredentialsPayload } from "../api/credentials"
import { PreferencesRoute } from "./AccountSettings"
import { PUBLIC_LOCALE_STORAGE_KEY } from "../i18n/publicLocale"

function makePayload(locale = "en"): CredentialsPayload {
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
      admin: false,
      role: "developer",
      agent_provider: "claude",
      chat_provider: null,
      codex_auth_mode: "api_key",
      agent_max_turns: 200,
      recent_chats_group_size: 10,
      provider_availability_pause_thresholds: { claude: 10, codex: 10 },
      provider_availability_overrides: {},
      scheduling_paused: false,
      question_eagerness: null,
      question_answer_timeout_seconds: null,
      auto_approve_mode: "never",
      locale
    },
    credential_status: {
      github_token: false,
      claude_oauth_token: false,
      codex_api_key: false,
      codex_auth_json: false,
      gemini_api_key: false,
      api_token: null
    },
    github_rate_limit: null,
    provider_availability: {},
    provider_routing_rules: [],
    options: {
      locales: ["en", "de", "la"],
      agent_providers: ["claude", "codex"],
      chat_providers: [],
      roles: ["developer", "product_owner"],
      codex_auth_modes: ["api_key", "chatgpt_login"],
      agent_max_turns: { min: 0, max: 1000 },
      recent_chats_group_size: { min: 1, max: 50 },
      clearable_credentials: [],
      auto_approve_modes: [{ value: "never", label: "Never", preview: "No auto-approval." }],
      provider_routing_options: { agent_providers: [], effort_levels: [] }
    }
  }
}

function renderPreferences(payload: CredentialsPayload) {
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (init?.method === "PATCH") return jsonResponse({ ...makePayload("la"), message: "Credentials updated." })
    if (String(input).endsWith("/options")) return jsonResponse({ options: payload.options })
    if (String(input).endsWith("/provider_routing_rules")) return jsonResponse({ provider_routing_rules: payload.provider_routing_rules })
    return jsonResponse(payload)
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/settings/preferences"]}>
          <Routes>
            <Route path="/settings/preferences" element={<PreferencesRoute />} />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
}

describe("Language switcher", () => {
  afterEach(async () => {
    await i18n.changeLanguage("en")
    vi.restoreAllMocks()
    localStorage.clear()
  })

  it("renders a language select with English, Deutsch, and Latina options", async () => {
    renderPreferences(makePayload("en"))

    const select = await screen.findByRole("combobox", { name: /language/i })
    expect(select).toBeInTheDocument()

    for (const name of ["English", "Deutsch", "Latina"]) {
      expect(within(select).getByRole("option", { name })).toBeInTheDocument()
    }
  })

  it("shows the user's stored locale as the selected value", async () => {
    renderPreferences(makePayload("de"))

    const select = await screen.findByRole("combobox", { name: /language/i })
    expect((select as HTMLSelectElement).value).toBe("de")
  })

  it("updates the language of the preferences page immediately", async () => {
    renderPreferences(makePayload("en"))

    const select = await screen.findByRole("combobox", { name: /language/i })
    fireEvent.change(select, { target: { value: "la" } })

    expect(await screen.findByRole("combobox", { name: "Lingua" })).toHaveValue("la")
    expect(document.documentElement.lang).toBe("la")
  })

  it("sends the updated locale to the API when saving", async () => {
    renderPreferences(makePayload("en"))

    const select = await screen.findByRole("combobox", { name: /language/i })
    fireEvent.change(select, { target: { value: "la" } })

    fireEvent.click(await screen.findByRole("button", { name: "Serva" }))

    await waitFor(() => {
      const save = vi.mocked(window.fetch).mock.calls.find(([url, init]) => url === "/api/v1/app/credentials" && init?.method === "PATCH")
      expect(JSON.parse(String(save?.[1]?.body))).toMatchObject({ user: { locale: "la" } })
      expect(JSON.parse(localStorage.getItem(PUBLIC_LOCALE_STORAGE_KEY) ?? "null")).toEqual({ locale: "la", pending: false })
    })
  })
})
