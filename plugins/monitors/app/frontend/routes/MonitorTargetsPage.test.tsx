import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { targetRecord } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

function renderPage(path = "/monitors/targets") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockApi(write?: (url: string, init: RequestInit) => Response | undefined) {
  return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    if (init?.method && init.method !== "GET") return Promise.resolve(write?.(url, init) ?? jsonResponse({ target: targetRecord() }, 201))
    return Promise.resolve(
      jsonResponse({
        targets: [
          targetRecord(),
          targetRecord({
            id: 2,
            name: "prod",
            base_url: "https://prod.example.com",
            credential_refs: [],
            monitors_count: 0,
            repository_id: 4,
            repository: { id: 4, slug: "acme/widgets" }
          })
        ],
        credentials: [
          { name: "staging-api-token", credential_type: "api_token" },
          { name: "prod-token", credential_type: "api_token" }
        ],
        repositories: [
          { id: 4, slug: "acme/widgets" },
          { id: 9, slug: "acme/api" }
        ]
      })
    )
  })
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorTargetsPage", () => {
  it("lists targets with their allow-list, credential references and revision source", async () => {
    mockApi()

    renderPage()

    const list = await screen.findByRole("list", { name: "Targets" })
    const staging = within(list)
      .getAllByRole("listitem")
      .find((item) => within(item).queryByText("staging"))!
    expect(within(staging).getByText("https://staging.example.com")).toBeInTheDocument()
    expect(within(staging).getByText("Allowed hosts: staging.example.com, api.example.com")).toBeInTheDocument()
    expect(within(staging).getByText("Credentials: api → staging-api-token")).toBeInTheDocument()
    expect(within(staging).getByText("No revision source")).toBeInTheDocument()
    expect(within(staging).getByText("No repository linked")).toBeInTheDocument()
    expect(within(staging).getByText("2 monitors")).toBeInTheDocument()
  })

  it("creates a target with an allow-list, a credential reference and a revision source", async () => {
    const spy = mockApi()
    renderPage()
    fireEvent.click(await screen.findByRole("button", { name: "New target" }))

    const form = screen.getByRole("form", { name: "New target" })
    fireEvent.change(within(form).getByLabelText("Name"), { target: { value: "canary" } })
    fireEvent.change(within(form).getByLabelText("Base URL"), { target: { value: "https://canary.example.com" } })
    fireEvent.change(within(form).getByLabelText("Allowed hosts (one per line)"), { target: { value: "cdn.example.com\n\n api.example.com " } })
    fireEvent.click(within(form).getByRole("button", { name: "Add credential" }))
    fireEvent.change(within(form).getByLabelText("Name of reference 1"), { target: { value: "api" } })
    fireEvent.change(within(form).getByLabelText("Credential of reference 1"), { target: { value: "prod-token" } })
    fireEvent.click(within(form).getByLabelText("Read the deployed revision from the target"))
    fireEvent.change(within(form).getByLabelText("Path"), { target: { value: "/version" } })
    fireEvent.change(within(form).getByLabelText("Credential"), { target: { value: "api" } })
    fireEvent.click(within(form).getByRole("button", { name: "Save target" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "POST")).toBe(true))
    const [url, init] = spy.mock.calls.find(([, call]) => call?.method === "POST") as [string, RequestInit]
    expect(url).toBe("/api/v1/app/monitors/targets")
    expect(JSON.parse(String(init.body))).toEqual({
      name: "canary",
      base_url: "https://canary.example.com",
      allowed_hosts: ["cdn.example.com", "api.example.com"],
      credential_refs: [{ name: "api", credential: "prod-token" }],
      repository_id: null,
      revision_source: { method: "GET", path: "/version", json_path: "$.revision", credential: "api" }
    })
  })

  it("links a repository for fix Jobs, shows the link, and can remove it", async () => {
    const spy = mockApi()
    renderPage()

    const list = await screen.findByRole("list", { name: "Targets" })
    const prod = within(list)
      .getAllByRole("listitem")
      .find((item) => within(item).queryByText("prod"))!
    expect(within(prod).getByText("Repository: acme/widgets")).toBeInTheDocument()

    fireEvent.click(await screen.findByRole("button", { name: "Edit target staging" }))
    const form = screen.getByRole("form", { name: "Edit target staging" })
    fireEvent.change(within(form).getByLabelText("Repository for fix Jobs"), { target: { value: "9" } })
    fireEvent.click(within(form).getByRole("button", { name: "Save target" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "PATCH")).toBe(true))
    const [, init] = spy.mock.calls.find(([, call]) => call?.method === "PATCH") as [string, RequestInit]
    expect(JSON.parse(String(init.body))).toMatchObject({ repository_id: 9 })
  })

  it("edits an existing target with PATCH", async () => {
    const spy = mockApi()
    renderPage()

    fireEvent.click(await screen.findByRole("button", { name: "Edit target prod" }))
    const form = screen.getByRole("form", { name: "Edit target prod" })
    fireEvent.change(within(form).getByLabelText("Base URL"), { target: { value: "https://prod2.example.com" } })
    fireEvent.click(within(form).getByRole("button", { name: "Save target" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "PATCH")).toBe(true))
    const [url, init] = spy.mock.calls.find(([, call]) => call?.method === "PATCH") as [string, RequestInit]
    expect(url).toBe("/api/v1/app/monitors/targets/2")
    expect(JSON.parse(String(init.body))).toMatchObject({ name: "prod", base_url: "https://prod2.example.com" })
  })

  it("shows what the rule service refused, one line per typed refusal", async () => {
    mockApi(() =>
      jsonResponse(
        {
          error: {
            code: "record_invalid",
            message: "Base URL is not an http or https URL.",
            issues: [
              { code: "record_invalid", path: ["base_url"], fields: {}, message: "Base URL is not an http or https URL." },
              {
                code: "credential_unresolved",
                path: ["credential_refs", "0", "credential"],
                fields: { name: "api", credential: "nope" },
                message: "The credential nope does not exist."
              }
            ]
          }
        },
        422
      )
    )
    renderPage()
    fireEvent.click(await screen.findByRole("button", { name: "New target" }))

    fireEvent.click(within(screen.getByRole("form", { name: "New target" })).getByRole("button", { name: "Save target" }))

    const refusals = await screen.findByRole("list", { name: "Reasons for the refusal" })
    expect(within(refusals).getByText("Base URL is not an http or https URL.")).toBeInTheDocument()
    expect(within(refusals).getByText("The credential nope does not exist.")).toBeInTheDocument()
    expect(
      within(refusals)
        .getAllByRole("listitem")
        .map((item) => item.getAttribute("data-refusal-code"))
    ).toEqual(["record_invalid", "credential_unresolved"])
    expect(screen.getByRole("form", { name: "New target" })).toBeInTheDocument()
  })
})
