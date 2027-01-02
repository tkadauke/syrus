import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import ConnectedAccountsSettings from "./ConnectedAccountsSettings"

vi.mock("@app/hooks/useT", () => ({
  useT: () => ({ t: (key: string, values?: Record<string, string>) => (key === "accounts.connect_provider" ? `Connect ${values?.provider}` : key) })
}))

function renderPage() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })}>
      <ConnectedAccountsSettings />
    </QueryClientProvider>
  )
}

afterEach(() => {
  vi.restoreAllMocks()
  window.history.replaceState(null, "", "/")
})

describe("ConnectedAccountsSettings", () => {
  it.each(["revoked", "missing", "disabled"])("does not substitute another connection for a %s rotation target", async (state) => {
    window.history.replaceState(null, "", "/settings/connected_accounts?action=rotatePersonal&target=7&action_account=1&action_revision=1")
    const account = {
      id: 7,
      provider: "mail",
      display_label: "Selected",
      authorization_kind: "personal_token",
      status: state === "revoked" ? "revoked" : "connected",
      granted_scopes: [],
      revision: "1"
    }
    vi.spyOn(window, "fetch").mockResolvedValueOnce(
      jsonResponse({
        action_account: 1,
        accounts: [...(state === "missing" ? [] : [account]), { ...account, id: 8, display_label: "Other", status: "connected" }],
        providers: state === "disabled" ? [] : [{ key: "mail", authorization_kind: "personal_token" }]
      })
    )
    renderPage()
    expect(await screen.findByText("actions.unavailable")).toBeVisible()
    expect(screen.queryByText("Other")).toBeNull()
    expect(screen.queryByRole("button", { name: "accounts.personal_token.rotate" })).toBeNull()
  })

  it.each(["edit", "rotatePersonal"])("binds %s to the opened account and revision", async (action) => {
    window.history.replaceState(null, "", "/settings/connected_accounts?action=" + action + "&target=7&action_account=1&action_revision=original")
    const account = {
      id: 7,
      provider: "mail",
      display_label: "Selected",
      authorization_kind: "personal_token",
      status: "connected",
      granted_scopes: [],
      revision: "original",
      read_only: false
    }
    const submissions: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (_url, init) => {
      if (init?.method === "PATCH") {
        submissions.push(JSON.parse(String(init.body)))
        return jsonResponse({ account: { ...account, revision: "changed" } })
      }
      return jsonResponse({
        action_account: 1,
        accounts: [{ ...account, revision: submissions.length ? "changed" : "original" }],
        providers: [{ key: "mail", authorization_kind: "personal_token", supports_read_only: true }]
      })
    })
    renderPage()
    if (action === "edit") fireEvent.click(await screen.findByRole("checkbox", { name: "accounts.read_only" }))
    else {
      fireEvent.change(await screen.findByLabelText("accounts.personal_token.rotate_label"), { target: { value: "replacement" } })
      fireEvent.click(screen.getByRole("button", { name: "accounts.personal_token.rotate" }))
    }
    await waitFor(() => expect(submissions).toContainEqual(expect.objectContaining({ action_account: "1", action_revision: "original" })))
    await waitFor(() => expect(window.location.search).toContain("action_revision=changed"))
  })

  it("shows account status, scopes, last use, and all management actions", async () => {
    vi.spyOn(window, "fetch").mockResolvedValueOnce(
      jsonResponse({
        accounts: [
          {
            id: 7,
            provider: "mail",
            display_label: "person@example.com",
            status: "connected",
            granted_scopes: ["mail.read"],
            read_only: false,
            acting_modes: ["as_self"],
            last_used_at: null,
            reauthorize_url: "/reauthorize",
            authorization_kind: "oauth"
          }
        ],
        providers: [{ key: "mail", display_name: "Mail", scopes: ["mail.read"], supports_read_only: true, authorization_kind: "oauth" }]
      })
    )

    renderPage()

    expect(await screen.findByText("person@example.com")).toBeInTheDocument()
    expect(screen.getByText("accounts.scopes")).toBeInTheDocument()
    expect(screen.getByText("accounts.last_used")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "accounts.reauthorize" })).toHaveAttribute("href", "/reauthorize")
    expect(screen.getByRole("button", { name: "accounts.disconnect" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Connect Mail" })).toHaveAttribute(
      "href",
      "/api/v1/app/connected_accounts/connect/mail?scopes=mail.read&read_only=true"
    )
  })

  it("persists the read-only toggle", async () => {
    const submissions: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/connected_accounts/accounts" && (!init?.method || init.method === "GET")) {
        return jsonResponse({
          accounts: [
            {
              id: 7,
              provider: "mail",
              display_label: "person@example.com",
              status: "connected",
              granted_scopes: ["mail.read"],
              read_only: submissions.length > 0,
              acting_modes: ["as_self"],
              last_used_at: null,
              reauthorize_url: "/reauthorize",
              authorization_kind: "oauth"
            }
          ],
          providers: []
        })
      }
      if (url === "/api/v1/app/connected_accounts/accounts/7" && init?.method === "PATCH") {
        submissions.push(JSON.parse(String(init.body)))
        return jsonResponse({ account: { id: 7, read_only: true } })
      }
      throw new Error(`Unexpected request ${url}`)
    })

    renderPage()
    fireEvent.click(await screen.findByRole("checkbox", { name: "accounts.read_only" }))

    await waitFor(() => expect(screen.getByRole("checkbox", { name: "accounts.read_only" })).toBeChecked())
    expect(submissions).toHaveLength(1)
    expect(submissions[0]).toEqual({ account: { read_only: true } })
  })

  it("shows provider capabilities and persists the per-user memory selection", async () => {
    const submissions: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/connected_accounts/accounts" && (!init?.method || init.method === "GET")) {
        return jsonResponse({
          accounts: [],
          providers: [],
          selected_memory_store: submissions.length ? "cognitum" : "agent_memory",
          memory_stores: [
            { key: "agent_memory", display_name: "Agent Memory", capabilities: ["prompt_context", "selective_deletion"] },
            { key: "cognitum", display_name: "Cognitum", capabilities: ["prompt_context", "chat_context_lines", "chat_instructions"] }
          ]
        })
      }
      if (url === "/api/v1/app/connected_accounts/memory_store" && init?.method === "PATCH") {
        submissions.push(JSON.parse(String(init.body)))
        return jsonResponse({ selected_memory_store: "cognitum" })
      }
      throw new Error(`Unexpected request ${url}`)
    })

    renderPage()

    expect(await screen.findByText("Cognitum")).toBeInTheDocument()
    expect(screen.getAllByText("memory.supported")).toHaveLength(2)
    expect(screen.getAllByText("memory.unsupported")).toHaveLength(2)
    fireEvent.click(screen.getByRole("radio", { name: "Cognitum" }))

    await waitFor(() => expect(screen.getByRole("radio", { name: "Cognitum" })).toBeChecked())
    expect(submissions).toHaveLength(1)
    expect(submissions[0]).toEqual({ memory_store: { provider: "cognitum" } })
  })

  it("submits personal tokens without rendering their values", async () => {
    const submissions: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/connected_accounts/accounts" && (!init?.method || init.method === "GET")) {
        return jsonResponse({
          accounts: [
            {
              id: 9,
              provider: "memory",
              display_label: submissions.length ? "Work memory" : "My memory",
              status: "connected",
              granted_scopes: ["memory.write"],
              read_only: false,
              acting_modes: ["as_owner"],
              last_used_at: null,
              reauthorize_url: "",
              authorization_kind: "personal_token"
            }
          ],
          providers: [{ key: "memory", display_name: "Memory", scopes: ["memory.write"], supports_read_only: false, authorization_kind: "personal_token" }]
        })
      }
      if (url === "/api/v1/app/connected_accounts/personal_tokens" && init?.method === "POST") {
        submissions.push(JSON.parse(String(init.body)))
        return jsonResponse({ account: { id: 9 } })
      }
      throw new Error(`Unexpected request ${url}`)
    })

    renderPage()
    fireEvent.change(await screen.findByRole("textbox", { name: "accounts.personal_token.label" }), { target: { value: "Work memory" } })
    fireEvent.change(screen.getByLabelText("accounts.personal_token.token"), { target: { value: "new-secret" } })
    fireEvent.click(screen.getByRole("button", { name: "Connect Memory" }))

    expect(await screen.findByRole("heading", { name: "Work memory" })).toBeInTheDocument()
    expect(submissions).toHaveLength(1)
    expect(submissions[0]).toEqual({
      account: { provider: "memory", token: "new-secret", display_label: "Work memory" }
    })
    expect(screen.queryByDisplayValue("new-secret")).not.toBeInTheDocument()
  })

  it("rotates a personal token through the owner account endpoint", async () => {
    const submissions: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/connected_accounts/accounts" && (!init?.method || init.method === "GET")) {
        return jsonResponse({
          accounts: [
            {
              id: 9,
              provider: "memory",
              display_label: submissions.length ? "Rotated memory" : "My memory",
              status: "connected",
              granted_scopes: ["memory.write"],
              read_only: false,
              acting_modes: ["as_owner"],
              last_used_at: null,
              reauthorize_url: "",
              authorization_kind: "personal_token"
            }
          ],
          providers: []
        })
      }
      if (url === "/api/v1/app/connected_accounts/accounts/9/personal_token" && init?.method === "PATCH") {
        submissions.push(JSON.parse(String(init.body)))
        return jsonResponse({ account: { id: 9 } })
      }
      throw new Error(`Unexpected request ${url}`)
    })

    renderPage()
    fireEvent.change(await screen.findByLabelText("accounts.personal_token.rotate_label"), { target: { value: "rotated-secret" } })
    fireEvent.click(screen.getByRole("button", { name: "accounts.personal_token.rotate" }))

    expect(await screen.findByRole("heading", { name: "Rotated memory" })).toBeInTheDocument()
    expect(submissions).toHaveLength(1)
    expect(submissions[0]).toEqual({ account: { token: "rotated-secret" } })
    expect(screen.queryByDisplayValue("rotated-secret")).not.toBeInTheDocument()
  })

  it("does not offer reauthorization or rotation for an account whose provider is unavailable", async () => {
    vi.spyOn(window, "fetch").mockResolvedValueOnce(
      jsonResponse({
        accounts: [
          {
            id: 9,
            provider: "missing",
            display_label: "Unavailable provider",
            status: "connected",
            granted_scopes: [],
            read_only: false,
            acting_modes: ["as_owner"],
            last_used_at: null,
            reauthorize_url: "",
            authorization_kind: "unknown"
          }
        ],
        providers: []
      })
    )

    renderPage()

    expect(await screen.findByText("Unavailable provider")).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "accounts.reauthorize" })).not.toBeInTheDocument()
    expect(screen.queryByLabelText("accounts.personal_token.rotate_label")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "accounts.disconnect" })).toBeInTheDocument()
  })
})
