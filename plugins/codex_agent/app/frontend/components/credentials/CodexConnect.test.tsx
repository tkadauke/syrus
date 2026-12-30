import { jsonResponse } from "@app/testSupport"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, describe, expect, it, vi } from "vitest"
import { CodexConnect } from "./CodexConnect"
import type { CredentialTestResult } from "@app/api/credentials"
import { APP_EVENT_RECEIVED_EVENT } from "@app/lib/appEvents"

function renderConnect(props: { onConnected?: (result: CredentialTestResult) => void; secondaryAction?: React.ReactNode } = {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <CodexConnect onConnected={props.onConnected ?? (() => {})} secondaryAction={props.secondaryAction} />
    </QueryClientProvider>
  )
}

const apiKeyValid: CredentialTestResult = { credential: "codex_api_key", ok: true, message: "Codex API key is valid.", details: {} }
const authJsonValid: CredentialTestResult = { credential: "codex_auth_json", ok: true, message: "Codex ChatGPT auth.json is valid.", details: {} }

function mockRoutes(routes: { patch?: () => Response; test?: () => Response; oauthStart?: () => Response; oauthExchange?: () => Response } = {}) {
  return vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    const method = init?.method ?? "GET"
    if (url.endsWith("/credentials") && method === "PATCH") return routes.patch?.() ?? jsonResponse({})
    if (url.endsWith("/test_credential")) return routes.test?.() ?? jsonResponse({ credential_test: apiKeyValid })
    if (url.endsWith("/codex_oauth_start"))
      return routes.oauthStart?.() ?? jsonResponse({ authorize_url: "https://auth.openai.com/oauth/authorize?state=abc", listener_started: true })
    if (url.endsWith("/codex_oauth_exchange")) return routes.oauthExchange?.() ?? jsonResponse({ credential_test: authJsonValid })
    throw new Error(`unexpected fetch: ${method} ${url}`)
  })
}

describe("CodexConnect", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("saves and validates an API key, calling onConnected only once the saved key tests OK", async () => {
    const fetchSpy = mockRoutes()
    const onConnected = vi.fn()
    renderConnect({ onConnected })

    fireEvent.change(screen.getByLabelText("Codex API key"), { target: { value: "sk-test-123" } })
    fireEvent.click(screen.getByRole("button", { name: "Connect" }))

    await waitFor(() => expect(onConnected).toHaveBeenCalledWith(apiKeyValid))
    const patchCall = fetchSpy.mock.calls.find(([url, init]) => init?.method === "PATCH" && String(url).endsWith("/credentials"))
    expect(JSON.parse(patchCall?.[1]?.body as string)).toMatchObject({ user: { codex_api_key: "sk-test-123", codex_auth_mode: "api_key" } })
  })

  it("surfaces a failed validation without calling onConnected", async () => {
    mockRoutes({ test: () => jsonResponse({ credential_test: { credential: "codex_api_key", ok: false, message: "OpenAI rejected this key.", details: {} } }) })
    const onConnected = vi.fn()
    renderConnect({ onConnected })

    fireEvent.change(screen.getByLabelText("Codex API key"), { target: { value: "sk-bad" } })
    fireEvent.click(screen.getByRole("button", { name: "Connect" }))

    await waitFor(() => expect(screen.getByText("OpenAI rejected this key.")).toBeInTheDocument())
    expect(onConnected).not.toHaveBeenCalled()
  })

  it("switches to ChatGPT login, authorizes, and auto-exchanges the callback code from the global app-event fanout", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue({} as Window)
    const fetchSpy = mockRoutes()
    const firstConnected = vi.fn()
    const secondConnected = vi.fn()

    async function authorize(code: string, onConnected: (result: CredentialTestResult) => void) {
      open.mockClear()
      const view = renderConnect({ onConnected })
      fireEvent.change(screen.getByRole("combobox", { name: "Codex authentication" }), { target: { value: "chatgpt_login" } })
      fireEvent.click(screen.getByRole("button", { name: "Authorize with ChatGPT" }))

      await waitFor(() => expect(screen.getByLabelText("ChatGPT authorization code")).toBeEnabled())
      expect(open).toHaveBeenCalledOnce()
      expect(open).toHaveBeenCalledWith("https://auth.openai.com/oauth/authorize?state=abc", "_blank")
      fireEvent(
        window,
        new CustomEvent(APP_EVENT_RECEIVED_EVENT, {
          detail: { type: "codex_oauth.callback", payload: { code } }
        })
      )

      await waitFor(() => expect(onConnected).toHaveBeenCalledWith(authJsonValid))
      return view
    }

    const firstRender = await authorize("auto-code", firstConnected)
    firstRender.unmount()
    await authorize("second-code", secondConnected)

    const exchangedCodes = fetchSpy.mock.calls
      .filter(([url]) => String(url).endsWith("/codex_oauth_exchange"))
      .map(([, init]) => JSON.parse(init?.body as string).code)
    expect(exchangedCodes).toEqual(["auto-code", "second-code"])
    expect(firstConnected).toHaveBeenCalledOnce()
    expect(secondConnected).toHaveBeenCalledOnce()
  })

  it("renders the host-provided secondary action", () => {
    mockRoutes()
    renderConnect({ secondaryAction: <button type="button">Cancel</button> })

    expect(screen.getByRole("button", { name: "Cancel" })).toBeInTheDocument()
  })
})
