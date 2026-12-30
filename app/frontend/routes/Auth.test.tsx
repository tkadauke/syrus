import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { describe, expect, it, vi, afterEach, beforeEach } from "vitest"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import type { ReactNode } from "react"
import { authRedirectTarget, PasswordRequestRoute, PasswordResetRoute, SignInRoute } from "./Auth"
import { jsonResponse } from "../testSupport"
import i18n, { supportedLocales } from "../i18n"
import { markPublicLocaleReconciled, PUBLIC_LOCALE_STORAGE_KEY, PUBLIC_LOCALE_TEACHING_KEY } from "../i18n/publicLocale"

function renderAt(path: string, routePath: string, element: ReactNode) {
  return render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route element={element} path={routePath} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

// jsdom KeyboardEventInit support for modifier flags varies; overriding
// getModifierState on a hand-built event is deterministic. React's synthetic
// event delegates getModifierState to the native event.
function pressKey(element: Element, type: "keydown" | "keyup", capsLock: boolean) {
  const event = new KeyboardEvent(type, { bubbles: true, cancelable: true, key: "a" })
  Object.defineProperty(event, "getModifierState", {
    value: (key: string) => key === "CapsLock" && capsLock
  })
  fireEvent(element, event)
}

describe("public language selector", () => {
  beforeEach(async () => {
    localStorage.clear()
    await i18n.changeLanguage("en")
  })

  afterEach(async () => {
    localStorage.clear()
    await i18n.changeLanguage("en")
  })

  it("is visible with endonyms and teaches the inferred browser choice", () => {
    renderAt("/session/new", "/session/new", <SignInRoute />)

    const select = screen.getByRole("combobox", { name: "Language" })
    const options = within(select).getAllByRole("option") as HTMLOptionElement[]
    expect(options.map((option) => option.value)).toEqual(supportedLocales)
    for (const [locale, name] of Object.entries({ en: "English", de: "Deutsch", la: "Latina" })) {
      expect(within(select).getByRole("option", { name })).toHaveValue(locale)
    }
    expect(screen.getByText(/We chose English from your browser settings/)).toBeInTheDocument()
  })

  it("changes all localized output, document language, and persists a pending preference", async () => {
    renderAt("/session/new", "/session/new", <SignInRoute />)
    fireEvent.change(screen.getByRole("combobox", { name: "Language" }), { target: { value: "de" } })

    expect(await screen.findByRole("heading", { name: "Anmelden" })).toBeInTheDocument()
    expect(document.documentElement.lang).toBe("de")
    expect(JSON.parse(localStorage.getItem(PUBLIC_LOCALE_STORAGE_KEY) ?? "null")).toEqual({ locale: "de", pending: true })
    expect(localStorage.getItem(PUBLIC_LOCALE_TEACHING_KEY)).toBe("dismissed")
    expect(screen.getByText(/Sprache wurde für diesen Browser/)).toBeInTheDocument()
  })

  it("converges on locale changes from another tab", async () => {
    renderAt("/passwords/new", "/passwords/new", <PasswordRequestRoute />)
    localStorage.setItem(PUBLIC_LOCALE_STORAGE_KEY, JSON.stringify({ locale: "la", pending: true }))
    window.dispatchEvent(new StorageEvent("storage", { key: PUBLIC_LOCALE_STORAGE_KEY }))

    await waitFor(() => expect(screen.getByRole("heading", { name: "Tesseram reponere" })).toBeInTheDocument())
    expect((screen.getByRole("combobox", { name: "Lingua" }) as HTMLSelectElement).value).toBe("la")
  })

  it("sends an explicit locale during sign-in when storage is unavailable", async () => {
    const storageWrite = vi.spyOn(Storage.prototype, "setItem").mockImplementation(() => {
      throw new DOMException("denied")
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => new Promise<Response>(() => {}))

    try {
      renderAt("/session/new", "/session/new", <SignInRoute />)
      fireEvent.change(screen.getByRole("combobox", { name: "Language" }), { target: { value: "de" } })
      fireEvent.change(screen.getByLabelText("E-Mail-Adresse"), { target: { value: "ada@example.org" } })
      fireEvent.change(screen.getByLabelText("Passwort"), { target: { value: "supersecret" } })
      fireEvent.click(screen.getByRole("button", { name: "Anmelden" }))

      const request = await waitFor(() => {
        const post = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/auth/session" && init?.method === "POST")
        expect(post).toBeDefined()
        return post![1]!
      })
      expect(JSON.parse(request.body as string)).toMatchObject({
        email_address: "ada@example.org",
        password: "supersecret",
        locale: "de"
      })
    } finally {
      storageWrite.mockRestore()
      fetchSpy.mockRestore()
      markPublicLocaleReconciled("de")
    }
  })
})

describe("SignInRoute", () => {
  it("shows configured external sign-in providers", async () => {
    vi.spyOn(window, "fetch").mockResolvedValueOnce(
      new Response(
        JSON.stringify({
          sign_in_providers: [{ key: "authelia", display_name: "Authelia", href: "/auth/authelia" }]
        }),
        { status: 200, headers: { "Content-Type": "application/json" } }
      )
    )

    renderAt("/session/new", "/session/new", <SignInRoute />)

    expect(await screen.findByRole("link", { name: "Sign in with Authelia" })).toHaveAttribute("href", "/auth/authelia")
  })

  it("shows the live email validity hint while typing", () => {
    renderAt("/session/new", "/session/new", <SignInRoute />)

    const hint = screen.getByTestId("email-validity")
    // Query the input once: after typing, the hint text joins the label's
    // accessible name, so the plain "Email address" lookup stops matching.
    const email = screen.getByLabelText("Email address")
    expect(hint.className).toContain("opacity-0")

    fireEvent.change(email, { target: { value: "ada@example" } })
    expect(hint.textContent).toContain("Doesn't look like an email address yet")

    fireEvent.change(email, { target: { value: "ada@example.org" } })
    expect(hint.textContent).toContain("Looks good")
  })

  it("surfaces a caps lock warning under the password field", () => {
    renderAt("/session/new", "/session/new", <SignInRoute />)

    const password = screen.getByLabelText("Password")
    const hint = screen.getByTestId("caps-lock")
    expect(hint.className).toContain("opacity-0")

    pressKey(password, "keydown", true)
    expect(hint.textContent).toContain("Caps Lock is on")
    expect(hint.className).toContain("text-amber-600")

    pressKey(password, "keyup", false)
    expect(hint.className).toContain("opacity-0")
  })
})

describe("SignInRoute passkey button", () => {
  function supportPasskeys() {
    vi.stubGlobal("PublicKeyCredential", class {})
    const get = vi.fn()
    vi.stubGlobal("navigator", Object.create(window.navigator, { credentials: { value: { get } } }))
    vi.spyOn(window, "fetch").mockImplementation(async (input) =>
      String(input) === "/api/v1/app/passkeys/authentication_options"
        ? jsonResponse({ challenge: "AQID" })
        : jsonResponse({ sign_in_providers: [] })
    )
    return get
  }

  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it("renders the passkey button when passkeys are supported", () => {
    supportPasskeys()
    renderAt("/session/new", "/session/new", <SignInRoute />)

    expect(screen.getByRole("button", { name: "Sign in with passkey" })).toBeInTheDocument()
  })

  it("hides the passkey button when passkeys are not supported", () => {
    vi.stubGlobal("PublicKeyCredential", undefined)
    renderAt("/session/new", "/session/new", <SignInRoute />)

    expect(screen.queryByRole("button", { name: "Sign in with passkey" })).toBeNull()
  })

  it("shows an error message when passkey sign-in fails", async () => {
    supportPasskeys().mockRejectedValue(new Error("bad credential"))
    renderAt("/session/new", "/session/new", <SignInRoute />)

    fireEvent.click(screen.getByRole("button", { name: "Sign in with passkey" }))

    expect(await screen.findByText("Passkey sign-in failed. Try your email and password instead.")).toBeInTheDocument()
  })

  it("does not show an error message when user cancels the passkey prompt", async () => {
    const cancelled = new DOMException("User cancelled", "NotAllowedError")
    const prompt = supportPasskeys().mockRejectedValue(cancelled)
    renderAt("/session/new", "/session/new", <SignInRoute />)

    fireEvent.click(screen.getByRole("button", { name: "Sign in with passkey" }))

    await waitFor(() => expect(prompt).toHaveBeenCalled())
    expect(await screen.findByRole("button", { name: "Sign in with passkey" })).toBeEnabled()
    expect(screen.queryByText(/Passkey sign-in failed/)).toBeNull()
  })
})

describe("PasswordRequestRoute", () => {
  it("shows the live email validity hint while typing", () => {
    renderAt("/passwords/new", "/passwords/new", <PasswordRequestRoute />)

    const hint = screen.getByTestId("email-validity")
    expect(hint.className).toContain("opacity-0")

    fireEvent.change(screen.getByLabelText("Email address"), { target: { value: "ada@example.org" } })
    expect(hint.textContent).toContain("Looks good")
  })
})

describe("PasswordResetRoute", () => {
  function validationResponse(ok = true) {
    return new Response(
      JSON.stringify(
        ok
          ? { usable: true }
          : {
              error: { code: "invalid_token", message: "Password reset link is invalid or has expired." }
            }
      ),
      { status: ok ? 200 : 422, headers: { "Content-Type": "application/json" } }
    )
  }

  it("validates before showing password inputs and offers a way back to sign in", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(validationResponse()))
    renderAt("/passwords/reset-token/edit", "/passwords/:token/edit", <PasswordResetRoute />)

    expect(screen.queryByLabelText("New password")).toBeNull()
    expect(screen.getByRole("status")).toHaveTextContent("Checking your password reset link")
    expect(await screen.findByLabelText("New password")).toHaveFocus()
    expect(screen.getByRole("link", { name: "Back to sign in" })).toHaveAttribute("href", "/session/new")
  })

  it("keeps invalid-token recovery links inside the /app-shell prefix", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(validationResponse(false)))
    renderAt("/app-shell/passwords/reset-token/edit", "/app-shell/passwords/:token/edit", <PasswordResetRoute />)

    expect(await screen.findByRole("alert")).toHaveTextContent("invalid or has expired")
    expect(screen.queryByLabelText("New password")).toBeNull()
    expect(screen.getByRole("link", { name: "Request a new reset link" })).toHaveAttribute("href", "/app-shell/passwords/new")
    expect(screen.getByRole("link", { name: "Back to sign in" })).toHaveAttribute("href", "/app-shell/session/new")
  })

  it("clears both password fields after a terminal reset error", async () => {
    const fetch = vi.fn(async (_input, init) => validationResponse(init?.method !== "PATCH"))
    vi.stubGlobal("fetch", fetch)
    renderAt("/passwords/reset-token/edit", "/passwords/:token/edit", <PasswordResetRoute />)

    const password = await screen.findByLabelText("New password")
    const confirmation = screen.getByLabelText("Confirm password")
    fireEvent.change(password, { target: { value: "new-secret-value" } })
    fireEvent.change(confirmation, { target: { value: "different-secret" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("invalid or has expired")
    expect(screen.queryByLabelText("New password")).toBeNull()
    expect(screen.queryByLabelText("Confirm password")).toBeNull()
  })
})

describe("authRedirectTarget", () => {
  it("keeps app-root redirects inside the /app-shell prefix", () => {
    expect(authRedirectTarget("/app-shell", "/dashboard")).toBe("/app-shell/dashboard")
  })

  it("leaves already-prefixed paths alone", () => {
    expect(authRedirectTarget("/app-shell", "/app-shell/onboarding")).toBe("/app-shell/onboarding")
  })

  it("passes absolute URLs through verbatim", () => {
    // after_authentication_path can replay session[:return_to_after_authenticating],
    // which is stored as the full request.url; prefixing it would build
    // "/app-shellhttp://..." and 404.
    expect(authRedirectTarget("/app-shell", "http://127.0.0.1:3000/app-shell/jobs/5")).toBe("http://127.0.0.1:3000/app-shell/jobs/5")
  })

  it("is a no-op outside the shell", () => {
    expect(authRedirectTarget("", "/dashboard")).toBe("/dashboard")
  })
})
