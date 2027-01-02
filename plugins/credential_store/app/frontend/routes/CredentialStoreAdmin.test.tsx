import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { actionHarness } from "@app/actions/testing"
import vault from "../actions/vault"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import { CredentialStoreAdmin, normalizeSshPrivateKey, sshCredentialPayload } from "./CredentialStoreAdmin"
import type { CredentialStorePayload } from "../api/credentialStore"

describe("CredentialStoreAdmin", () => {
  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
    window.localStorage.clear()
  })

  it("normalizes raw and JSON SSH private keys without changing their contents or passphrases", () => {
    const key = "-----BEGIN OPENSSH PRIVATE KEY-----\nline one  \nline two\n-----END OPENSSH PRIVATE KEY-----"
    expect(normalizeSshPrivateKey(key)).toBe(`${key}\n`)
    expect(normalizeSshPrivateKey(`${key}\n\n`)).toBe(`${key}\n`)
    expect(JSON.parse(sshCredentialPayload(key, " passphrase \n"))).toEqual({ private_key: `${key}\n`, passphrase: " passphrase \n" })
    expect(JSON.parse(sshCredentialPayload(JSON.stringify({ private_key: `${key}\n\n`, passphrase: "json passphrase\n" })))).toEqual({
      private_key: `${key}\n`,
      passphrase: "json passphrase\n"
    })
  })

  it.each([
    ["create", "New credential"],
    ["edit", "Edit credential"],
    ["rotate", "Rotate Deploy token"],
    ["revoke", /Revoke .*Deploy token/]
  ] as const)("hands %s to a cancellable credential screen", async (action, name) => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload({ credentials: [credential()] })))
    renderRoute(<CredentialStoreAdmin />, `/credential_store#action=${action}&id=1&revision=2026-10-02T12:00:00Z`)
    const dialog = await screen.findByRole("dialog", { name })
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(screen.queryByRole("dialog")).toBeNull()
    expect(fetchSpy.mock.calls.every(([, init]) => !init?.method || init.method === "GET")).toBe(true)
  })

  it.each(["probe", "inspect"])("opens SSH enrollment for %s without submitting a key", async (action) => {
    vi.spyOn(window, "fetch").mockImplementation(async () =>
      jsonResponse(payload({ options: { credential_types: [{ name: "ssh_private_key", label: "SSH private key" }] } }))
    )
    renderRoute(<CredentialStoreAdmin />, `/credential_store#action=${action}&account=1`)
    const dialog = await screen.findByRole("dialog")
    expect(within(dialog).getByLabelText("Credential type")).toHaveValue("ssh_private_key")
    expect(within(dialog).getByLabelText("Scope target")).toHaveValue("1")
    expect(within(dialog).getByLabelText("Manual known-hosts line")).toHaveValue("")
    expect(within(dialog).getByLabelText(action === "probe" ? "Primary host" : "Manual known-hosts line")).toHaveFocus()
  })

  it("frames the normal credential page without an admin eyebrow", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />, "/credential_store")

    expect(await screen.findByRole("heading", { name: "Credential Store" })).toBeInTheDocument()
    expect(screen.queryByText("Admin")).not.toBeInTheDocument()
  })

  it("renders safe metadata and opens write-only edit fields without exposing secret payloads", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          credentials: [
            credential({
              name: "Deploy token",
              safe_metadata: { host: "github.com", username: "deploy-bot" }
            })
          ]
        })
      )
    )

    renderRoute(<CredentialStoreAdmin />)

    expect(await screen.findByText("Deploy token")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    fireEvent.click(within(screen.getByRole("menu")).getByLabelText("Safe metadata"))
    expect(screen.getAllByText(/github.com/).length).toBeGreaterThan(0)
    expect(screen.queryByText("super-secret-token")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Edit" }))

    const dialog = screen.getByRole("dialog", { name: "Edit credential" })
    const payloadField = within(dialog).getByLabelText("Payload") as HTMLTextAreaElement
    expect(payloadField.value).toBe("")
    expect(payloadField).toHaveAttribute("autocomplete", "new-password")
    expect(screen.queryByDisplayValue("super-secret-token")).not.toBeInTheDocument()
  })

  it("opens a create modal, saves the draft, and closes after success", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/credentials") && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({ credential: credential({ name: "CI token", safe_metadata: { host: "ci.example.com" } }), message: "Credential created." })
        )
      }
      return Promise.resolve(jsonResponse(payload({ credentials: [] })))
    })

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    const dialog = screen.getByRole("dialog", { name: "New credential" })
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "CI token" } })
    fireEvent.change(within(dialog).getByLabelText("Credential type"), { target: { value: "credential_store.generic" } })
    fireEvent.change(within(dialog).getByLabelText("Scope target"), { target: { value: "1" } })
    fireEvent.change(within(dialog).getByLabelText("Payload"), { target: { value: "super-secret-token" } })
    fireEvent.change(within(dialog).getByLabelText("Safe metadata"), { target: { value: '{"host":"ci.example.com"}' } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Create credential" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credential_store/credentials", expect.objectContaining({ method: "POST" })))
    expect(requestCredential(fetchSpy, "/api/v1/app/credential_store/credentials", "POST")).toEqual(
      expect.objectContaining({
        name: "CI token",
        payload: "super-secret-token",
        safe_metadata: { host: "ci.example.com" }
      })
    )
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "New credential" })).not.toBeInTheDocument())
    expect(await screen.findByText("CI token")).toBeInTheDocument()
    expect(screen.queryByText("super-secret-token")).not.toBeInTheDocument()
  })

  it("creates an SSH credential through labeled fields and validates allowed hosts without JSON", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/credentials") && init?.method === "POST")
        return Promise.resolve(jsonResponse({ credential: credential({ credential_type: "ssh_private_key" }), message: "Credential created." }))
      return Promise.resolve(jsonResponse(payload({ credentials: [], options: { credential_types: [{ name: "ssh_private_key", label: "SSH private key" }] } })))
    })
    renderRoute(<CredentialStoreAdmin />)
    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    const dialog = screen.getByRole("dialog", { name: "New credential" })
    fireEvent.change(within(dialog).getByLabelText("Credential type"), { target: { value: "ssh_private_key" } })
    expect(within(dialog).queryByLabelText("Safe metadata")).not.toBeInTheDocument()
    expect(within(dialog).queryByLabelText("New Allowed tools value")).not.toBeInTheDocument()
    expect(within(dialog).getByText(/Typed SSH execution is available automatically/)).toBeInTheDocument()
    expect(within(dialog).getByRole("checkbox", { name: /credential\.ssh-agent/ })).not.toBeChecked()
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Production SSH" } })
    fireEvent.change(within(dialog).getByLabelText("Scope target"), { target: { value: "1" } })
    fireEvent.change(within(dialog).getByLabelText("Private key"), { target: { value: "PRIVATE KEY" } })
    fireEvent.change(within(dialog).getByLabelText("Primary host"), { target: { value: "host.example" } })
    fireEvent.change(within(dialog).getByLabelText("SSH username"), { target: { value: "deploy" } })
    const hostInput = within(dialog).getByLabelText("New Allowed SSH hosts value")
    fireEvent.change(hostInput, { target: { value: "bad host" } })
    expect(within(dialog).getByText("Enter a valid hostname or IP address.")).toBeInTheDocument()
    fireEvent.change(hostInput, { target: { value: "host.example" } })
    const hosts = within(dialog).getByRole("group", { name: "Allowed SSH hosts" })
    fireEvent.click(within(hosts).getByRole("button", { name: "Add" }))
    fireEvent.click(within(dialog).getByRole("button", { name: "Create credential" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credential_store/credentials", expect.objectContaining({ method: "POST" })))
    const body = requestCredential(fetchSpy, "/api/v1/app/credential_store/credentials", "POST")
    expect(JSON.parse(String(body.payload))).toEqual({ private_key: "PRIVATE KEY\n" })
    expect(body.safe_metadata).toEqual(expect.objectContaining({ host: "host.example", username: "deploy", port: 22 }))
    expect(body.target_constraints).toEqual(expect.objectContaining({ allowed_hosts: ["host.example"] }))
    expect(body.allowed_tools).toEqual([])
  })

  it("does not offer raw wrappers for a plugin-managed credential type", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/credentials") && init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ credential: credential({ credential_type: "connected_accounts.oauth", allowed_tools: [] }), message: "Credential created." })
        )
      return Promise.resolve(
        jsonResponse(
          payload({
            credentials: [],
            options: { credential_types: [{ name: "connected_accounts.oauth", label: "Connected account", plugin: "connected_accounts" }] }
          })
        )
      )
    })

    renderRoute(<CredentialStoreAdmin />)
    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    const dialog = screen.getByRole("dialog", { name: "New credential" })
    fireEvent.change(within(dialog).getByLabelText("Credential type"), { target: { value: "connected_accounts.oauth" } })

    expect(within(dialog).queryByRole("checkbox", { name: /credential\.exec/ })).not.toBeInTheDocument()
    expect(within(dialog).getByText(/managed by its plugin/)).toBeInTheDocument()
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Connected account" } })
    fireEvent.change(within(dialog).getByLabelText("Scope target"), { target: { value: "1" } })
    fireEvent.change(within(dialog).getByLabelText("Payload"), { target: { value: "oauth-payload" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Create credential" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credential_store/credentials", expect.objectContaining({ method: "POST" })))
    expect(requestCredential(fetchSpy, "/api/v1/app/credential_store/credentials", "POST").allowed_tools).toEqual([])
  })

  it.each(["mysql_db_browser.connection", "credential_store.postgresql_connection"])("opts %s into checks without editing managed tools", async (type) => {
    const record = credential({
      credential_type: type,
      plugin_managed: true,
      invariant_access: "off",
      allowed_tools: ["browser.read"],
      allowed_surfaces: ["admin"]
    })
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(jsonResponse(init?.method === "PATCH" ? { credential: record } : payload({ credentials: [record] })))
      )
    renderRoute(<CredentialStoreAdmin />)
    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    const dialog = within(screen.getByRole("dialog", { name: "Edit credential" }))
    const access = dialog.getByLabelText(/Data Invariants access/)
    expect(access).toHaveValue("off")
    expect(access).toHaveDisplayValue("Off")
    fireEvent.change(access, { target: { value: "preview" } })
    expect(access).toHaveDisplayValue("Preview only")
    fireEvent.change(access, { target: { value: "checks" } })
    expect(access).toHaveDisplayValue("Background checks")
    expect(dialog.getByText(/Both options allow validation and previews/)).toBeVisible()
    fireEvent.click(dialog.getByRole("button", { name: "Save changes" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credential_store/credentials/1", expect.objectContaining({ method: "PATCH" })))
    expect(requestCredential(fetchSpy, "/api/v1/app/credential_store/credentials/1", "PATCH")).toMatchObject({
      invariant_access: "checks",
      allowed_surfaces: ["admin", "api"],
      allowed_tools: ["browser.read"]
    })
  })

  it("keeps wrappers protected when editing a credential whose plugin type is unavailable", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          credentials: [
            credential({
              credential_type: "connected_accounts.oauth",
              plugin_managed: true,
              allowed_tools: []
            })
          ],
          options: { credential_types: [{ name: "credential_store.generic", label: "Generic secret", plugin: "credential_store" }] }
        })
      )
    )

    renderRoute(<CredentialStoreAdmin />)
    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    const dialog = screen.getByRole("dialog", { name: "Edit credential" })

    expect(within(dialog).getByLabelText("Credential type")).toBeDisabled()
    expect(within(dialog).queryByRole("checkbox", { name: /credential\.exec/ })).not.toBeInTheDocument()
    expect(within(dialog).getByText(/managed by its plugin/)).toBeInTheDocument()
  })

  it("previews a discovered fingerprint and requires explicit confirmation", async () => {
    const knownHost = "host.example ssh-ed25519 AAAATEST"
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/probe") && init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ enrollment: { host: "host.example", port: 22, key_type: "ssh-ed25519", fingerprint: "SHA256:new", known_host: knownHost } })
        )
      if (path.endsWith("/confirm") && init?.method === "POST")
        return Promise.resolve(
          jsonResponse({ enrollment: { host: "host.example", port: 22, key_type: "ssh-ed25519", fingerprint: "SHA256:new", known_host: knownHost } })
        )
      return Promise.resolve(
        jsonResponse(
          payload({
            credentials: [
              credential({
                credential_type: "ssh_private_key",
                safe_metadata: { host: "host.example", username: "deploy", fingerprint: "SHA256:old", known_host: "host.example ssh-ed25519 OLD" }
              })
            ],
            options: { credential_types: [{ name: "ssh_private_key", label: "SSH private key" }] }
          })
        )
      )
    })
    renderRoute(<CredentialStoreAdmin />)
    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Discover host key" }))
    expect((await screen.findAllByText(/SHA256:new/)).length).toBeGreaterThan(0)
    expect(screen.getByText(/replaces SHA256:old/)).toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => String(input).endsWith("/confirm"))).toBe(false)
    fireEvent.click(screen.getByRole("button", { name: "Confirm host-key replacement" }))
    await waitFor(() => expect(fetchSpy.mock.calls.some(([input]) => String(input).endsWith("/confirm"))).toBe(true))
  })

  it("hands the exact candidate to the confirmation control without sending host data to Actions", async () => {
    const harness = actionHarness(vault)
    const requests: string[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = String(input)
      if (url.endsWith("/actions/discover")) {
        requests.push(String(init?.body))
        return jsonResponse({ rows: [{ key: "confirm" }], failed: false })
      }
      if (url.endsWith("/inspect"))
        return jsonResponse({
          enrollment: { host: "host.example", port: 22, key_type: "ssh-ed25519", fingerprint: "SHA256:new", known_host: "host.example ssh-ed25519 TEST" }
        })
      return jsonResponse(payload({ options: { credential_types: [{ name: "ssh_private_key", label: "SSH private key" }] } }))
    })
    let store: ReturnType<typeof useActionContext> = null
    function Capture() {
      store = useActionContext()
      return <CredentialStoreAdmin />
    }
    try {
      renderRoute(
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: {} }}>
          <Capture />
        </ActionScope>,
        "/credential_store#action=inspect&account=1"
      )
      const dialog = await screen.findByRole("dialog")
      fireEvent.change(within(dialog).getByLabelText("Primary host"), { target: { value: "host.example" } })
      fireEvent.change(within(dialog).getByLabelText("Manual known-hosts line"), { target: { value: "host.example ssh-ed25519 TEST" } })
      fireEvent.click(within(dialog).getByRole("button", { name: /Validate pasted key/ }))
      const confirm = await within(dialog).findByRole("button", { name: /Confirm and enroll this key/ })
      harness.context.publish({ focus: store!.snapshot().focus })
      const row = (await harness.search("Confirm host key"))[0]
      expect(await harness.client.prepare(row)!.execute()).toMatchObject({ status: "handoff" })
      await waitFor(() => expect(confirm).toHaveFocus())
      expect(requests.join("")).not.toMatch(/host.example|SHA256:new|ssh-ed25519/)
    } finally {
      harness.dispose()
    }
  })

  it("invalidates an enrolled host key when the host or port changes", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const existing = credential({
        credential_type: "ssh_private_key",
        safe_metadata: { host: "host.example", username: "deploy", port: 22, fingerprint: "SHA256:old", known_host: "host.example ssh-ed25519 OLD" }
      })
      if (String(input).endsWith("/credentials/1") && init?.method === "PATCH")
        return Promise.resolve(
          jsonResponse({ credential: { ...existing, safe_metadata: { host: "new.example", username: "deploy", port: 2222 } }, message: "Credential updated." })
        )
      return Promise.resolve(
        jsonResponse(payload({ credentials: [existing], options: { credential_types: [{ name: "ssh_private_key", label: "SSH private key" }] } }))
      )
    })
    renderRoute(<CredentialStoreAdmin />)
    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    const dialog = screen.getByRole("dialog")
    expect(within(dialog).getByText(/Host key enrolled: SHA256:old/)).toBeInTheDocument()

    fireEvent.change(within(dialog).getByLabelText("Primary host"), { target: { value: "new.example" } })
    expect(within(dialog).getByText(/No host key enrolled/)).toBeInTheDocument()

    fireEvent.change(within(dialog).getByLabelText("SSH port"), { target: { value: "2222" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Save changes" }))
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    const body = requestCredential(vi.mocked(window.fetch), "/api/v1/app/credential_store/credentials/1", "PATCH")
    expect(body).not.toHaveProperty("payload")
    expect(body.safe_metadata).toEqual(expect.not.objectContaining({ known_host: expect.anything(), fingerprint: expect.anything() }))
  })

  it("submits edit metadata without sending a blank payload", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/credentials/1") && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ credential: credential({ safe_metadata: { host: "git.example.com" } }), message: "Credential updated." }))
      }
      return Promise.resolve(jsonResponse(payload()))
    })

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    const dialog = screen.getByRole("dialog", { name: "Edit credential" })
    fireEvent.change(within(dialog).getByLabelText("Safe metadata"), { target: { value: '{"host":"git.example.com"}' } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Save changes" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/credential_store/credentials/1", expect.objectContaining({ method: "PATCH" })))
    const body = requestCredential(fetchSpy, "/api/v1/app/credential_store/credentials/1", "PATCH")
    expect(body).not.toHaveProperty("payload")
    expect(body.safe_metadata).toEqual({ host: "git.example.com" })
    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    fireEvent.click(within(screen.getByRole("menu")).getByLabelText("Safe metadata"))
    expect(await screen.findByText(/git.example.com/)).toBeInTheDocument()
  })

  it("cancels create and edit modals without submitting", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    fireEvent.change(within(screen.getByRole("dialog", { name: "New credential" })).getByLabelText("Name"), { target: { value: "Do not save" } })
    fireEvent.click(within(screen.getByRole("dialog", { name: "New credential" })).getByRole("button", { name: "Cancel" }))
    expect(screen.queryByRole("dialog", { name: "New credential" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Edit" }))
    fireEvent.click(within(screen.getByRole("dialog", { name: "Edit credential" })).getByRole("button", { name: "Cancel" }))
    expect(screen.queryByRole("dialog", { name: "Edit credential" })).not.toBeInTheDocument()
    expect(fetchSpy.mock.calls.every(([, init]) => (init?.method ?? "GET") === "GET")).toBe(true)
  })

  it("shows enabled plugin credential types and omits disabled plugin type names", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          options: {
            credential_types: [
              { name: "credential_store.generic", label: "Generic secret", plugin: "credential_store" },
              { name: "k8s_cluster.kubeconfig", label: "Kubernetes kubeconfig", plugin: "k8s_cluster" }
            ]
          }
        })
      )
    )

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    const typeSelect = screen.getByLabelText("Credential type")
    expect(within(typeSelect).getByRole("option", { name: /credential_store\.generic/ })).toBeInTheDocument()
    expect(within(typeSelect).getByRole("option", { name: /k8s_cluster\.kubeconfig/ })).toBeInTheDocument()
  })

  it("keeps disabled-plugin type names out of the type selector", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    const typeSelect = screen.getByLabelText("Credential type")
    expect(within(typeSelect).getByRole("option", { name: /credential_store\.generic/ })).toBeInTheDocument()
    expect(within(typeSelect).queryByRole("option", { name: /k8s_cluster\.kubeconfig/ })).not.toBeInTheDocument()
  })

  it("shows local JSON validation errors without submitting", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    const dialog = screen.getByRole("dialog", { name: "New credential" })
    fireEvent.change(within(dialog).getByLabelText("Safe metadata"), { target: { value: "{" } })
    fireEvent.change(within(dialog).getByLabelText("Target constraints"), { target: { value: "[]" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Create credential" }))

    expect(await within(dialog).findByText("Safe metadata must be valid JSON.")).toBeInTheDocument()
    expect(within(dialog).getByText("Target constraints must be a JSON object.")).toBeInTheDocument()
    expect(fetchSpy.mock.calls.every(([, init]) => (init?.method ?? "GET") === "GET")).toBe(true)
  })

  it("clears stale save API errors when the credential modal is reopened", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/credentials") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ error: { message: "Name has already been taken." } }, 422))
      }
      return Promise.resolve(jsonResponse(payload()))
    })

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "New credential" }))
    let dialog = screen.getByRole("dialog", { name: "New credential" })
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Deploy token" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Create credential" }))

    expect(await within(dialog).findByText("Name has already been taken.")).toBeInTheDocument()
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(screen.queryByRole("dialog", { name: "New credential" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "New credential" }))
    dialog = screen.getByRole("dialog", { name: "New credential" })
    expect(within(dialog).queryByText("Name has already been taken.")).not.toBeInTheDocument()
  })

  it("surfaces disabled-plugin API errors", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        {
          error: { code: "plugin_disabled", message: "Credential Store is disabled." }
        },
        404
      )
    )

    renderRoute(<CredentialStoreAdmin />)

    expect(await screen.findByText("Credential Store is disabled.")).toBeInTheDocument()
  })

  it("rotates with a write-only payload from a modal and closes after success", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/1/rotate") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ credential: credential({ last_rotated_at: "2026-10-02T12:30:00Z" }), message: "Credential rotated." }))
      }
      return Promise.resolve(jsonResponse(payload()))
    })

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "Rotate" }))
    const dialog = screen.getByRole("dialog", { name: "Rotate Deploy token" })
    const rotateInput = within(dialog).getByLabelText("New payload for Deploy token") as HTMLTextAreaElement
    fireEvent.change(rotateInput, { target: { value: "new-secret" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Rotate" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/credential_store/credentials/1/rotate",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ credential: { payload: "new-secret" } })
        })
      )
    })
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Rotate Deploy token" })).not.toBeInTheDocument())
    expect(screen.queryByText("new-secret")).not.toBeInTheDocument()
  })

  it("keeps the rotate modal open and surfaces API errors", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/1/rotate") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ error: { message: "Payload is too short." } }, 422))
      }
      return Promise.resolve(jsonResponse(payload()))
    })

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "Rotate" }))
    const dialog = screen.getByRole("dialog", { name: "Rotate Deploy token" })
    fireEvent.change(within(dialog).getByLabelText("New payload for Deploy token"), { target: { value: "x" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Rotate" }))

    expect(await within(dialog).findByText("Payload is too short.")).toBeInTheDocument()
    expect(screen.getByRole("dialog", { name: "Rotate Deploy token" })).toBeInTheDocument()
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(screen.queryByRole("dialog", { name: "Rotate Deploy token" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Rotate" }))
    const reopenedDialog = screen.getByRole("dialog", { name: "Rotate Deploy token" })
    expect(within(reopenedDialog).queryByText("Payload is too short.")).not.toBeInTheDocument()
  })

  it("renders revocation state after revoke succeeds", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/1/revoke") && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ credential: credential({ revoked_at: "2026-10-02T12:00:00Z", active: false }), message: "Credential revoked." }))
      }
      return Promise.resolve(jsonResponse(payload()))
    })

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "Revoke" }))

    expect(await screen.findByText("Revoked")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Revoke" })).toBeDisabled()
  })

  it("renders the default desktop data table columns", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />)

    expect(await screen.findByRole("columnheader", { name: "Name" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Credential type" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Scope" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Target" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Status" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Last used" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Last rotated" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Expires" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()
  })

  it("offers a visible text filter in the shared FilterBar", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />)

    fireEvent.click(await screen.findByRole("button", { name: "+ Add filter" }))

    expect(screen.getByRole("button", { name: "Text text" })).toBeInTheDocument()
  })

  it("filters credentials from the shared FilterBar q parameter", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          credentials: [
            credential({ id: 1, name: "Deploy token", revoked_at: null, active: true }),
            credential({ id: 2, name: "Legacy token", revoked_at: "2026-10-02T12:00:00Z", active: false })
          ]
        })
      )
    )

    renderRoute(<CredentialStoreAdmin />, `/admin/credential_store?q=${encodeFilter({ and: [{ field: "status", op: "is", value: "revoked" }] })}`)

    expect(await screen.findByText("Legacy token")).toBeInTheDocument()
    expect(screen.queryByText("Deploy token")).not.toBeInTheDocument()
  })

  it("sorts the desktop table through sortable column headers", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        payload({
          credentials: [credential({ id: 1, name: "Beta token" }), credential({ id: 2, name: "Alpha token" })]
        })
      )
    )

    renderRoute(<CredentialStoreAdmin />)

    expect(await credentialRowNames()).toEqual(["Alpha token", "Beta token"])
    fireEvent.click(screen.getByRole("button", { name: /Name/ }))
    expect(await credentialRowNames()).toEqual(["Beta token", "Alpha token"])
  })

  it("uses the fixed mobile credential list without column configuration", async () => {
    mockViewport("mobile")
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))

    renderRoute(<CredentialStoreAdmin />)

    expect(await screen.findByText("Deploy token")).toBeInTheDocument()
    expect(screen.queryByRole("table")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Columns" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Rotate" })).toBeInTheDocument()
  })
})

async function credentialRowNames() {
  const table = await screen.findByRole("table")
  return within(table)
    .getAllByRole("row")
    .filter((row) => within(row).queryAllByRole("cell").length > 0)
    .map((row) => within(row).getByText(/token$/).textContent)
}

function renderRoute(children: ReactNode, initialEntry = "/admin/credential_store") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[initialEntry]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

function encodeFilter(filter: Record<string, unknown>) {
  return window
    .btoa(unescape(encodeURIComponent(JSON.stringify(filter))))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "")
}

function requestCredential(fetchSpy: { mock: { calls: Array<[unknown, RequestInit?]> } }, path: string, method: string) {
  const call = fetchSpy.mock.calls.find(([input, init]) => String(input) === path && init?.method === method)
  expect(call).toBeTruthy()
  return JSON.parse(String(call?.[1]?.body)).credential as Record<string, unknown>
}

function mockViewport(viewport: "desktop" | "mobile") {
  vi.stubGlobal("matchMedia", (query: string) => ({
    matches: viewport === "mobile" ? query.includes("max-width") : query.includes("min-width"),
    media: query,
    onchange: null,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
    addListener: vi.fn(),
    removeListener: vi.fn(),
    dispatchEvent: vi.fn()
  }))
}

function payload(
  overrides: Partial<Omit<CredentialStorePayload, "options">> & { options?: Partial<CredentialStorePayload["options"]> } = {}
): CredentialStorePayload {
  const base: CredentialStorePayload = {
    credentials: [credential()],
    options: {
      credential_types: [{ name: "credential_store.generic", label: "Generic secret", plugin: "credential_store" }],
      credential_wrappers: [
        { name: "credential.exec", credential_types: ["*"], description: "Materialize for a child process." },
        { name: "credential.ssh-agent", credential_types: ["ssh_private_key"], description: "Load into a temporary SSH agent." }
      ],
      scopes: [
        { value: "user", label: "User" },
        { value: "repository", label: "Repository" },
        { value: "team", label: "Team" },
        { value: "instance", label: "Instance" }
      ],
      safe_metadata_keys: ["host", "username", "fingerprint", "cluster", "context", "base_url"],
      target_constraint_keys: ["allowed_hosts", "allowed_kube_contexts", "allowed_url_prefixes"],
      users: [{ id: 1, label: "Operator", detail: "operator@example.com" }],
      repositories: [{ id: 10, label: "acme/widgets" }],
      teams: [{ id: 20, label: "Deployers" }]
    }
  }
  return {
    ...base,
    ...overrides,
    options: { ...base.options, ...overrides.options }
  }
}

function credential(overrides: Partial<CredentialStorePayload["credentials"][number]> = {}): CredentialStorePayload["credentials"][number] {
  return {
    id: 1,
    name: "Deploy token",
    description: null,
    credential_type: "credential_store.generic",
    scope_type: "user",
    scope_id: 1,
    scope_label: "Operator",
    safe_metadata: { host: "github.com" },
    target_constraints: { allowed_hosts: ["github.com"] },
    allowed_surfaces: ["workflow"],
    allowed_tools: ["git.push"],
    plugin_managed: false,
    effective_typed_consumers: [],
    explicit_wrapper_grants: [],
    expires_at: null,
    last_rotated_at: "2026-10-02T12:00:00Z",
    revoked_at: null,
    active: true,
    can_manage: true,
    created_by: { id: 1, display_name: "Operator", email_address: "operator@example.com" },
    owner_user: { id: 1, display_name: "Operator", email_address: "operator@example.com" },
    last_access: null,
    created_at: "2026-10-02T11:00:00Z",
    updated_at: "2026-10-02T12:00:00Z",
    ...overrides
  }
}
