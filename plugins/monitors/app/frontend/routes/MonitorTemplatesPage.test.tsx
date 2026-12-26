import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

afterEach(() => vi.restoreAllMocks())

describe("MonitorTemplatesPage", () => {
  it("lists templates and creates one with variables and a definition", async () => {
    const template = {
      id: 4,
      name: "Tenant health",
      version_number: 1,
      variable_names: ["tenant"],
      definition: { steps: [], teardown: [] },
      monitors_count: 0,
      monitors: [],
      updated_at: null
    }
    const spy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) => Promise.resolve(init?.method === "POST" ? jsonResponse({ template }) : jsonResponse({ templates: [template] })))
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/admin/monitors/templates"]}>
          <MonitorsPage />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Tenant health")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "New template" }))
    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "Regions" } })
    fireEvent.change(screen.getByLabelText("Variables (comma-separated)"), { target: { value: "region, locale" } })
    fireEvent.click(screen.getByRole("button", { name: "Save template" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "POST")).toBe(true))
    const [, init] = spy.mock.calls.find(([, request]) => request?.method === "POST") as [string, RequestInit]
    expect(JSON.parse(String(init.body))).toEqual({ name: "Regions", variable_names: ["region", "locale"], definition: { steps: [], teardown: [] } })
  })

  it("edits variable rows when template variables change", async () => {
    const template = {
      id: 4,
      name: "Tenant health",
      version_number: 1,
      variable_names: ["tenant"],
      definition: { steps: [], teardown: [] },
      monitors_count: 1,
      monitors: [{ id: 9, name: "Acme", variables: { tenant: "acme" } }],
      updated_at: null
    }
    const spy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(init?.method === "PATCH" ? jsonResponse({ template, monitor_versions: [] }) : jsonResponse({ templates: [template] }))
      )
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/admin/monitors/templates"]}>
          <MonitorsPage />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Tenant health")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Edit" }))
    fireEvent.change(screen.getByLabelText("Variables (comma-separated)"), { target: { value: "region" } })
    fireEvent.change(screen.getByLabelText("Acme: region"), { target: { value: "eu" } })
    fireEvent.click(screen.getByRole("button", { name: "Save template" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "PATCH")).toBe(true))
    const [, init] = spy.mock.calls.find(([, request]) => request?.method === "PATCH") as [string, RequestInit]
    expect(JSON.parse(String(init.body))).toMatchObject({ variable_names: ["region"], monitor_variables: { "9": { region: "eu" } } })
  })
})
