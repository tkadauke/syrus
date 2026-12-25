import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { refusalPayload, targetEntry, targetsPayload } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

type Call = { method: string; url: string; body: Record<string, unknown> | null }

function mockServer(handlers: Record<string, (call: Call) => Response>) {
  const calls: Call[] = []
  vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    const method = (init?.method ?? "GET").toUpperCase()
    const call: Call = { method, url, body: typeof init?.body === "string" ? (JSON.parse(init.body) as Record<string, unknown>) : null }
    calls.push(call)
    const key = Object.keys(handlers).find((candidate) => {
      const [verb, suffix] = candidate.split(" ")
      return verb === method && url.endsWith(suffix)
    })
    return Promise.resolve(key ? handlers[key](call) : jsonResponse({}, 404))
  })
  return calls
}

function renderPage() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/monitors/targets"]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

const modules =
  (can_change = true) =>
  () =>
    jsonResponse({ shared_modules: [{ id: 4, name: "helpers", description: "Shared", version_number: 2, source: "export const a = 1" }], can_change })

afterEach(() => vi.restoreAllMocks())

describe("MonitorTargetsPage", () => {
  it("lists targets with their allow-list, credential references and revision source", async () => {
    mockServer({ "GET /monitors/targets": () => jsonResponse(targetsPayload()), "GET /monitors/shared_modules": modules() })
    renderPage()

    const list = await screen.findByRole("list", { name: "Targets" })
    const item = within(list).getByText("staging").closest("li") as HTMLElement
    expect(within(item).getByText("staging.example.com, api.example.com")).toBeInTheDocument()
    expect(within(item).getByText("api → staging-api-token")).toBeInTheDocument()
    expect(within(item).getByText("GET /version $.revision")).toBeInTheDocument()
    expect(within(item).getByText("2 monitors")).toBeInTheDocument()
  })

  it("creates a target from the form, choosing credentials from the store and a revision source", async () => {
    const calls = mockServer({
      "GET /monitors/targets": () => jsonResponse(targetsPayload({ targets: [] })),
      "GET /monitors/shared_modules": modules(),
      "POST /monitors/targets": () => jsonResponse({ target: targetEntry({ id: 2, name: "prod" }) }, 201)
    })
    renderPage()
    fireEvent.click(await screen.findByRole("button", { name: "New target" }))

    fireEvent.change(screen.getByLabelText("Name", { selector: "#target-name" }), { target: { value: "prod" } })
    fireEvent.change(screen.getByLabelText("Base URL"), { target: { value: "https://prod.example.com" } })
    fireEvent.change(screen.getByLabelText("Allowed hosts, one per line"), { target: { value: "api.example.com\ncdn.example.com" } })
    fireEvent.click(screen.getByRole("button", { name: "Add credential reference" }))
    fireEvent.change(screen.getByLabelText("Reference name"), { target: { value: "api" } })
    const credential = screen.getByLabelText("Credential", { selector: "select" })
    expect(
      within(credential)
        .getAllByRole("option")
        .map((option) => option.textContent)
    ).toEqual(["Choose a credential", "staging-api-token", "other-token"])
    fireEvent.change(credential, { target: { value: "staging-api-token" } })
    fireEvent.click(screen.getByLabelText("The target reports its deployed revision"))
    fireEvent.change(screen.getByLabelText("Path"), { target: { value: "/version" } })
    fireEvent.change(screen.getByLabelText("Credential reference"), { target: { value: "api" } })
    fireEvent.click(screen.getByRole("button", { name: "Save target" }))

    await waitFor(() => expect(calls.some((call) => call.method === "POST")).toBe(true))
    expect(calls.find((call) => call.method === "POST")?.body).toEqual({
      name: "prod",
      base_url: "https://prod.example.com",
      allowed_hosts: ["api.example.com", "cdn.example.com"],
      credential_refs: [{ name: "api", credential: "staging-api-token" }],
      revision_source: { method: "GET", path: "/version", json_path: "$.revision", credential: "api" }
    })
  })

  it("edits a target and sends a null revision source when it is switched off", async () => {
    const calls = mockServer({
      "GET /monitors/targets": () => jsonResponse(targetsPayload()),
      "GET /monitors/shared_modules": modules(),
      "PATCH /monitors/targets/1": () => jsonResponse({ target: targetEntry() })
    })
    renderPage()
    fireEvent.click(within(await screen.findByRole("list", { name: "Targets" })).getByRole("button", { name: "Edit" }))

    expect(screen.getByRole("form", { name: "Edit target staging" })).toBeInTheDocument()
    expect(screen.getByLabelText("Allowed hosts, one per line")).toHaveValue("staging.example.com\napi.example.com")
    fireEvent.click(screen.getByLabelText("The target reports its deployed revision"))
    fireEvent.click(screen.getByRole("button", { name: "Save target" }))

    await waitFor(() => expect(calls.some((call) => call.method === "PATCH")).toBe(true))
    expect(calls.find((call) => call.method === "PATCH")?.body).toMatchObject({
      revision_source: null,
      credential_refs: [{ name: "api", credential: "staging-api-token" }]
    })
  })

  it("shows the rule service's refusals for an unknown credential and keeps the form open", async () => {
    const refused = refusalPayload([
      { code: "credential_unresolved", path: ["credential_refs", "0", "credential"], message: "Credential ghost was not found." }
    ])
    mockServer({
      "GET /monitors/targets": () => jsonResponse(targetsPayload()),
      "GET /monitors/shared_modules": modules(),
      "PATCH /monitors/targets/1": () => jsonResponse(refused.body, refused.status)
    })
    renderPage()
    fireEvent.click(within(await screen.findByRole("list", { name: "Targets" })).getByRole("button", { name: "Edit" }))

    fireEvent.click(screen.getByRole("button", { name: "Save target" }))

    const list = await screen.findByRole("list", { name: "Reasons the change was refused" })
    expect(within(list).getByRole("listitem")).toHaveAttribute("data-refusal-code", "credential_unresolved")
    expect(within(list).getByText("credential_refs.0.credential")).toBeInTheDocument()
    expect(screen.getByRole("form", { name: "Edit target staging" })).toBeInTheDocument()
  })

  it("hides every change control from someone who is not an operator", async () => {
    mockServer({ "GET /monitors/targets": () => jsonResponse(targetsPayload({ can_change: false })), "GET /monitors/shared_modules": modules(false) })
    renderPage()

    expect(await screen.findByText(/Only an operator can change monitors/)).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "New target" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Edit" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "New module" })).not.toBeInTheDocument()
  })

  it("creates and updates a shared module, showing a type error the rule service reports", async () => {
    const refused = refusalPayload([{ code: "script_type_error", path: ["source"], message: "(helpers) 1:7 Type string is not assignable." }])
    let attempts = 0
    const calls = mockServer({
      "GET /monitors/targets": () => jsonResponse(targetsPayload()),
      "GET /monitors/shared_modules": modules(),
      "PATCH /monitors/shared_modules/4": () =>
        attempts++ === 0
          ? jsonResponse(refused.body, refused.status)
          : jsonResponse({ shared_module: { id: 4, name: "helpers", description: "Shared", version_number: 3, source: "export const a = 2" } })
    })
    renderPage()
    const list = await screen.findByRole("list", { name: "Shared modules" })
    fireEvent.click(within(list).getByRole("button", { name: "Edit" }))
    fireEvent.change(screen.getByLabelText("Script source (TypeScript)"), { target: { value: "export const a: string = 1" } })
    fireEvent.click(screen.getByRole("button", { name: "Save module" }))

    expect(await screen.findByText(/Type string is not assignable/)).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Script source (TypeScript)"), { target: { value: "export const a = 2" } })
    fireEvent.click(screen.getByRole("button", { name: "Save module" }))

    await waitFor(() => expect(screen.queryByRole("form", { name: "Edit module helpers" })).not.toBeInTheDocument())
    expect(calls.filter((call) => call.method === "PATCH").map((call) => call.body)).toEqual([
      { source: "export const a: string = 1" },
      { source: "export const a = 2" }
    ])
  })
})
