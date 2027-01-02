import { mockClipboardWrite } from "../test/app/viewport"
import { restoreAppTestGlobals } from "../test/app/lifecycle"
import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactElement } from "react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"
import { AccountProfileRoute, AgentSettingsRoute, CredentialsRoute, PreferencesRoute } from "./AccountSettings"
import { MOTION_PERMISSION_STORAGE_KEY, persistMotionPermission } from "../lib/shakeToReportPermission"

function credentialsPayload(overrides: Record<string, unknown> = {}) {
  return {
    user: {
      id: 1,
      email_address: "ada@example.com",
      name: "Ada Lovelace",
      first_name: "Ada",
      last_name: "Lovelace",
      profile_location: null,
      profile_company: null,
      profile_website: null,
      display_name: "Ada Lovelace",
      handle: "ada-lovelace",
      github_handle: null,
      profile_bio: null,
      avatar_url: null,
      admin: true,
      role: "operator",
      agent_provider: "claude",
      chat_provider: null,
      codex_auth_mode: "api_key",
      agent_max_turns: 200,
      recent_chats_group_size: 10,
      scheduling_paused: false,
      mobile_chat_auto_hide_header: false,
      auto_approve_mode: "never",
      locale: "en"
    },
    credential_status: {
      gemini_api_key: false,
      github_token: false,
      claude_oauth_token: false,
      codex_api_key: false,
      codex_auth_json: false,
      api_token: true
    },
    github_rate_limit: null,
    provider_availability: {},
    provider_routing_rules: [],
    options: {
      locales: ["en", "de", "la"],
      agent_providers: ["claude"],
      chat_providers: [],
      roles: ["operator"],
      codex_auth_modes: ["api_key"],
      agent_max_turns: { min: 0, max: 1000 },
      recent_chats_group_size: { min: 1, max: 50 },
      clearable_credentials: [],
      auto_approve_modes: [{ value: "never", label: "Never", preview: "No direct rule." }],
      provider_routing_options: { agent_providers: [], effort_levels: [] }
    },
    ...overrides
  }
}

function renderRoute(payload = credentialsPayload(), route: ReactElement = <CredentialsRoute />) {
  const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((url) => {
    if (String(url).endsWith("/credentials/options")) return Promise.resolve(jsonResponse({ options: payload.options }))
    if (String(url).endsWith("/credentials/provider_routing_rules"))
      return Promise.resolve(jsonResponse({ provider_routing_rules: payload.provider_routing_rules }))
    return Promise.resolve(jsonResponse(payload))
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>{route}</MemoryRouter>
    </QueryClientProvider>
  )
  return fetchSpy
}

describe("AccountSettings ApiTokenPanel", () => {
  afterEach(restoreAppTestGlobals)
  afterEach(() => vi.restoreAllMocks())

  it("lets a non-admin create and revoke a named token while keeping Default", async () => {
    const initial = credentialsPayload()
    initial.user.admin = false
    const fetchSpy = renderRoute(initial)
    const panel = await screen.findByRole("region", { name: "API tokens" })
    const input = within(panel).getByRole("textbox", { name: "Token name" })
    const generate = within(panel).getByRole("button", { name: "Generate token" })
    expect(generate).toBeDisabled()
    fireEvent.change(input, { target: { value: "Laptop" } })
    fetchSpy.mockImplementation((url, init) => {
      if (String(url) === "/api/v1/app/credentials/api_tokens" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            credential_status: {
              ...initial.credential_status,
              api_tokens: [
                { id: null, name: "Default" },
                { id: 42, name: JSON.parse(String(init.body)).name }
              ]
            },
            new_api_token: "syrus_laptop"
          })
        )
      }
      if (String(url) === "/api/v1/app/credentials/api_tokens/42" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse({ credential_status: { ...initial.credential_status, api_tokens: [{ id: null, name: "Default" }] } }))
      }
      return Promise.resolve(jsonResponse({ options: initial.options }))
    })
    fireEvent.click(generate)
    expect(await within(panel).findByText("syrus_laptop")).toBeVisible()
    const write = mockClipboardWrite()
    fireEvent.click(within(panel).getByRole("button", { name: "Copy API token" }))
    expect(write).toHaveBeenLastCalledWith("syrus_laptop")
    expect(input).toHaveValue("")
    const row = (await within(panel).findByText("Laptop")).closest("li")!
    fireEvent.click(within(row).getByRole("button", { name: "Revoke" }))
    const dialog = await screen.findByRole("dialog", { name: /Laptop/ })
    fireEvent.click(within(dialog).getByRole("button", { name: "Confirm" }))
    await waitFor(() => expect(within(panel).queryByText("Laptop")).not.toBeInTheDocument())
    expect(within(panel).queryByText("syrus_laptop")).not.toBeInTheDocument()
    expect(within(panel).queryByRole("button", { name: "Copy API token" })).not.toBeInTheDocument()
    expect(within(panel).getByText("Default")).toBeVisible()
  })

  it("opens confirm dialog instead of window.confirm when rotating a token", async () => {
    renderRoute()

    const rotateButton = await screen.findByRole("button", { name: "Rotate token" })
    fireEvent.click(rotateButton)

    const dialog = await screen.findByRole("dialog", { name: /token/i })
    expect(within(dialog).getByRole("button", { name: "Confirm" })).toBeEnabled()
  })

  it("marks revoking a token as destructive in the confirmation dialog", async () => {
    renderRoute()

    const revokeButton = await screen.findByRole("button", { name: "Revoke" })
    fireEvent.click(revokeButton)

    const dialog = await screen.findByRole("dialog", { name: /token/i })
    expect(within(dialog).getByRole("button", { name: "Confirm" })).toHaveClass("bg-danger")
  })

  it("calls the rotate API when the user confirms", async () => {
    const fetchSpy = renderRoute()
    fetchSpy.mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/credentials/rotate_api_token" && init?.method === "POST") {
        return Promise.resolve(jsonResponse(credentialsPayload({ message: "Token rotated.", new_api_token: "new-tok-123" })))
      }
      return Promise.resolve(jsonResponse(credentialsPayload()))
    })

    const rotateButton = await screen.findByRole("button", { name: "Rotate token" })
    fireEvent.click(rotateButton)

    const dialog = await screen.findByRole("dialog", { name: /token/i })
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/credentials/rotate_api_token", expect.anything())
    fireEvent.click(within(dialog).getByRole("button", { name: "Confirm" }))
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credentials/rotate_api_token", expect.objectContaining({ method: "POST" }))
    })
  })

  it("calls the revoke API when the user confirms", async () => {
    const fetchSpy = renderRoute()
    fetchSpy.mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/credentials/revoke_api_token" && init?.method === "DELETE") {
        return Promise.resolve(jsonResponse(credentialsPayload({ message: "Token revoked." })))
      }
      return Promise.resolve(jsonResponse(credentialsPayload()))
    })

    const revokeButton = await screen.findByRole("button", { name: "Revoke" })
    fireEvent.click(revokeButton)

    const dialog = await screen.findByRole("dialog", { name: /token/i })
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/credentials/revoke_api_token", expect.anything())
    fireEvent.click(within(dialog).getByRole("button", { name: "Confirm" }))
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credentials/revoke_api_token", expect.objectContaining({ method: "DELETE" }))
    })
  })

  it("does not call the rotate API when the user cancels", async () => {
    const fetchSpy = renderRoute()
    fireEvent.click(await screen.findByRole("button", { name: "Rotate token" }))
    const dialog = await screen.findByRole("dialog", { name: /token/i })
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    await waitFor(() => expect(dialog).not.toBeInTheDocument())
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/credentials/rotate_api_token", expect.anything())
  })

  it("does not call the revoke API when the user cancels", async () => {
    const fetchSpy = renderRoute()
    fireEvent.click(await screen.findByRole("button", { name: "Revoke" }))
    const dialog = await screen.findByRole("dialog", { name: /token/i })
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    await waitFor(() => expect(dialog).not.toBeInTheDocument())
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/credentials/revoke_api_token", expect.anything())
  })
})

describe("AccountSettings form primitives", () => {
  afterEach(() => {
    window.localStorage.clear()
    vi.restoreAllMocks()
  })

  it("associates profile labels with their controls", async () => {
    renderRoute(credentialsPayload(), <AccountProfileRoute />)

    const displayName = await screen.findByLabelText("Display name")
    const displayNameLabel = screen.getByText("Display name")
    expect(displayName).toHaveAttribute("id")
    expect(displayNameLabel).toHaveAttribute("for", displayName.id)

    const bio = screen.getByRole("textbox", { name: "Profile bio" })
    expect(bio.tagName).toBe("TEXTAREA")
    expect(screen.getByText("Profile bio")).toHaveAttribute("for", bio.id)
  })

  it("keeps sign-in security and passkeys on Profile instead of Credentials", async () => {
    renderRoute(credentialsPayload(), <AccountProfileRoute />)

    expect(await screen.findByText("Sign-in & security")).toBeInTheDocument()
    expect(screen.getByText("Passkeys")).toBeInTheDocument()
    cleanup()

    renderRoute(credentialsPayload(), <CredentialsRoute />)
    await screen.findByText("Credentials")
    expect(screen.queryByText("Passkeys")).not.toBeInTheDocument()
    expect(screen.queryByText("Linked sign-in identities")).not.toBeInTheDocument()
  })

  it("submits the same profile payload fields through the migrated form primitives", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/credentials" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse(credentialsPayload({ message: "Credentials updated." })))
      }

      return Promise.resolve(jsonResponse(credentialsPayload()))
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <AccountProfileRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.change(await screen.findByLabelText("Display name"), { target: { value: "Ada Operator" } })
    fireEvent.change(screen.getByLabelText("First name"), { target: { value: "Ada" } })
    fireEvent.change(screen.getByLabelText("Last name"), { target: { value: "Operator" } })
    fireEvent.change(screen.getByLabelText("Company"), { target: { value: "Analytical Engines" } })
    fireEvent.change(screen.getByLabelText("Location"), { target: { value: "London" } })
    fireEvent.change(screen.getByLabelText("Website"), { target: { value: "https://example.com" } })
    fireEvent.change(screen.getByLabelText("GitHub handle"), { target: { value: "ada" } })
    fireEvent.change(screen.getByLabelText("Avatar URL"), { target: { value: "https://example.com/avatar.png" } })
    fireEvent.change(screen.getByLabelText("Profile bio"), { target: { value: "Keeps forms honest." } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find((call) => call[0] === "/api/v1/app/credentials" && call[1]?.method === "PATCH")
      expect(JSON.parse(String(patchCall?.[1]?.body)).user).toEqual(
        expect.objectContaining({
          name: "Ada Operator",
          first_name: "Ada",
          last_name: "Operator",
          profile_company: "Analytical Engines",
          profile_location: "London",
          profile_website: "https://example.com",
          github_handle: "ada",
          avatar_url: "https://example.com/avatar.png",
          profile_bio: "Keeps forms honest."
        })
      )
    })
  })

  it("describes agent settings with Form help text", async () => {
    renderRoute(credentialsPayload(), <AgentSettingsRoute />)

    const fallback = await screen.findByLabelText("Auto-approval fallback")
    const help = screen.getByText("No direct rule.")
    expect(fallback).toHaveAttribute("aria-describedby", help.id)
    expect(screen.queryByText(/This preview is not saved/)).not.toBeInTheDocument()
    expect(screen.queryByRole("region", { name: "Color" })).not.toBeInTheDocument()
  })

  it("cross-links agent settings to chat credentials and repository overrides", async () => {
    renderRoute(credentialsPayload(), <AgentSettingsRoute />)

    await screen.findByLabelText("Agent provider")
    expect(screen.getByRole("link", { name: "Credentials" })).toHaveAttribute("href", "/credentials")
    expect(screen.getByRole("link", { name: "Repositories" })).toHaveAttribute("href", "/repositories")
    expect(screen.getByText(/default agent provider for new Jobs/i).closest("p")).toHaveTextContent(
      "This is the default agent provider for new Jobs. It's separate from your chat provider in Credentials and from per-repository overrides under Repositories."
    )
  })

  it("cross-links chat credentials to default agent settings and repository overrides", async () => {
    const base = credentialsPayload()
    renderRoute(
      credentialsPayload({
        options: {
          ...base.options,
          chat_providers: ["claude"],
          chat_provider_labels: { claude: "Claude" }
        }
      }),
      <CredentialsRoute />
    )

    await screen.findByLabelText("Chat provider")
    expect(screen.getByRole("link", { name: "Agent Settings" })).toHaveAttribute("href", "/settings/agent")
    expect(screen.getByRole("link", { name: "Repositories" })).toHaveAttribute("href", "/repositories")
    expect(screen.getByText(/separate from the default Job agent provider/i).closest("p")).toHaveTextContent(
      "This is separate from the default Job agent provider in Agent Settings and from per-repository overrides under Repositories."
    )
  })

  it("associates preference labels with select controls", async () => {
    renderRoute(credentialsPayload(), <PreferencesRoute />)

    const language = await screen.findByRole("combobox", { name: "Language" })
    expect(screen.getByText("Language")).toHaveAttribute("for", language.id)
  })

  it("renders and saves the mobile chat auto-hide header preference", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/credentials" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            credentialsPayload({
              user: { ...credentialsPayload().user, mobile_chat_auto_hide_header: true },
              message: "Credentials updated."
            })
          )
        )
      }

      return Promise.resolve(jsonResponse(credentialsPayload()))
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    client.setQueryData(["me"], { mobile_chat_auto_hide_header: false })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PreferencesRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const checkbox = await screen.findByRole("checkbox", { name: "Auto-hide chat header on mobile" })
    expect(checkbox).not.toBeChecked()
    expect(
      screen.getByText("Hides the top app header while you scroll down in a chat and reveals it when you scroll up or tap the chat background.")
    ).toBeInTheDocument()

    fireEvent.click(checkbox)
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find((call) => call[0] === "/api/v1/app/credentials" && call[1]?.method === "PATCH")
      expect(JSON.parse(String(patchCall?.[1]?.body)).user).toEqual(
        expect.objectContaining({
          mobile_chat_auto_hide_header: true
        })
      )
    })
    await waitFor(() => expect(client.getQueryState(["me"])?.isInvalidated).toBe(true))
  })

  it("shows and resets the saved shake-to-report motion permission", async () => {
    window.localStorage.setItem(MOTION_PERMISSION_STORAGE_KEY, "granted")
    const fetchSpy = renderRoute(credentialsPayload(), <PreferencesRoute />)

    const permissions = await screen.findByRole("region", { name: "Browser permissions" })
    expect(permissions).toBeInTheDocument()
    expect(screen.getByText("Shake-to-report motion")).toBeInTheDocument()
    expect(screen.getByText("Granted")).toBeInTheDocument()

    fireEvent.click(within(permissions).getByRole("button", { name: "Reset" }))

    expect(window.localStorage.getItem(MOTION_PERMISSION_STORAGE_KEY)).toBeNull()
    expect(screen.getByText("Not set")).toBeInTheDocument()
    expect(within(permissions).getByRole("status")).toHaveTextContent("Motion permission reset. Shake-to-report can ask again after your next tap.")
    expect(fetchSpy.mock.calls.some((call) => call[0] === "/api/v1/app/credentials" && call[1]?.method === "PATCH")).toBe(false)
  })

  it("updates the browser permissions panel when the hook persists permission later", async () => {
    renderRoute(credentialsPayload(), <PreferencesRoute />)

    expect(await screen.findByRole("region", { name: "Browser permissions" })).toBeInTheDocument()
    expect(screen.getByText("Not set")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Reset" })).toBeDisabled()

    act(() => {
      persistMotionPermission("denied")
    })

    expect(screen.getByText("Denied")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Reset" })).toBeEnabled()
  })

  it("shows unavailable storage without breaking preferences", async () => {
    const storage = window.localStorage
    vi.stubGlobal("localStorage", {
      clear: storage.clear.bind(storage),
      getItem: () => {
        throw new Error("storage unavailable")
      },
      key: storage.key.bind(storage),
      get length() {
        return storage.length
      },
      removeItem: storage.removeItem.bind(storage),
      setItem: storage.setItem.bind(storage)
    } satisfies Storage)
    renderRoute(credentialsPayload(), <PreferencesRoute />)

    expect(await screen.findByRole("region", { name: "Browser permissions" })).toBeInTheDocument()
    expect(screen.getByText("Storage unavailable")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Reset" })).toBeDisabled()
    expect(screen.getByLabelText("Language")).toBeInTheDocument()
  })
})
