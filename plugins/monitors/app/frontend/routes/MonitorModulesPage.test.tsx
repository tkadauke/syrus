import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

const MODULE = { id: 4, name: "helpers", description: "Create a Job", version_number: 2, source: "export const a = 1\n", updated_at: "2026-12-23T10:00:00Z" }

function mockApi() {
  return vi
    .spyOn(window, "fetch")
    .mockImplementation((_input, init) =>
      Promise.resolve(init?.method && init.method !== "GET" ? jsonResponse({ module: MODULE }) : jsonResponse({ modules: [MODULE] }))
    )
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorModulesPage", () => {
  it("lists modules and saves a new version of one module's source", async () => {
    const spy = mockApi()
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/admin/monitors/modules"]}>
          <MonitorsPage />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const list = await screen.findByRole("list", { name: "Shared modules" })
    expect(within(list).getByText("helpers")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Edit module helpers" }))
    const form = screen.getByRole("form", { name: "Edit module helpers" })
    fireEvent.change(within(form).getByLabelText("Source (TypeScript)"), { target: { value: "export const a = 2\n" } })
    fireEvent.click(within(form).getByRole("button", { name: "Save module" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "PATCH")).toBe(true))
    const [url, init] = spy.mock.calls.find(([, call]) => call?.method === "PATCH") as [string, RequestInit]
    expect(url).toBe("/api/v1/app/admin/monitors/modules/4")
    expect(JSON.parse(String(init.body))).toEqual({ source: "export const a = 2\n" })
  })

  it("creates a module with a name, description and source", async () => {
    const spy = mockApi()
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/admin/monitors/modules"]}>
          <MonitorsPage />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(await screen.findByRole("button", { name: "New module" }))
    const form = screen.getByRole("form", { name: "New shared module" })
    fireEvent.change(within(form).getByLabelText("Name"), { target: { value: "orders" } })
    fireEvent.change(within(form).getByLabelText("Source (TypeScript)"), { target: { value: "export const x = 1\n" } })
    fireEvent.click(within(form).getByRole("button", { name: "Save module" }))

    await waitFor(() => expect(spy.mock.calls.some(([, init]) => init?.method === "POST")).toBe(true))
    const [, init] = spy.mock.calls.find(([, call]) => call?.method === "POST") as [string, RequestInit]
    expect(JSON.parse(String(init.body))).toEqual({ name: "orders", description: "", source: "export const x = 1\n" })
  })
})
