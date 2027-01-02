import { jsonResponse } from "../testSupport"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import type { EpicFormPayload } from "../api/epics"
import { EpicForm, EpicFormRoute } from "./EpicForm"

function formPayload(overrides: Partial<EpicFormPayload["epic"]> = {}): EpicFormPayload {
  return {
    epic: {
      id: null,
      title: "Raise the forum",
      description: "Install tasteful columns.",
      owner_user_id: null,
      owner_status: "unclaimed",
      owner_user: null,
      repository_id: 1,
      github_issue_url: "",
      epic_dependency_policy: "linear",
      resolved_epic_dependency_policy: "linear",
      epic_path: null,
      ...overrides
    },
    repositories: [{ id: 1, slug: "acme/widgets", epic_dependency_policy: "linear" }],
    dashboard_epics_path: "/dashboard/epics"
  }
}

function renderForm(mode: "new" | "edit", payload = formPayload()) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <EpicForm mode={mode} payload={payload} prefix="" />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("EpicForm create buttons", () => {
  afterEach(() => vi.restoreAllMocks())

  it.each(["1", "999"])("uses only the requested repository when opening a new epic for %s", async (requested) => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(formPayload({ repository_id: null })))
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MemoryRouter initialEntries={["/epics/new?repository_id=" + requested]}>
          <EpicFormRoute mode="new" />
        </MemoryRouter>
      </QueryClientProvider>
    )
    if (requested === "1") {
      expect(await screen.findByDisplayValue("acme/widgets")).toBeTruthy()
    } else {
      expect(await screen.findByText("Unable to load epic form.")).toBeTruthy()
      expect(screen.queryByDisplayValue("acme/widgets")).toBeNull()
    }
  })

  it("preserves unsaved fields when the payload refetches", () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const initialPayload = formPayload({ id: 3, epic_path: "/epics/3" })
    const { rerender } = render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <EpicForm mode="edit" payload={initialPayload} prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.change(screen.getByRole("textbox", { name: "Title" }), { target: { value: "Unsaved title" } })
    rerender(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <EpicForm mode="edit" payload={formPayload({ id: 3, title: "Server title", epic_path: "/epics/3" })} prefix="" />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(screen.getByRole("textbox", { name: "Title" })).toHaveValue("Unsaved title")
  })

  it("does not offer create-and-start for a new empty Epic", () => {
    renderForm("new")

    expect(screen.queryByRole("button", { name: "Create Epic & Start Implementing" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Create Epic" })).toHaveAttribute("type", "submit")
  })

  it("submits a plain create without the start flag", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Epic created.", redirect_to: "/epics/3", epic: formPayload().epic }))
    renderForm("new")

    fireEvent.click(screen.getByRole("button", { name: "Create Epic" }))

    await waitFor(() => {
      const create = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/epics" && init?.method === "POST")
      expect(JSON.parse(String(create?.[1]?.body))).not.toHaveProperty("start")
    })
  })

  it("plain-creates on implicit form submission (Enter key) — never create-and-start", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Epic created.", redirect_to: "/epics/3", epic: formPayload().epic }))
    renderForm("new")

    expect(screen.getByRole("button", { name: "Create Epic" })).toHaveAttribute("type", "submit")

    const submit = screen.getByRole<HTMLButtonElement>("button", { name: "Create Epic" })
    fireEvent.submit(submit.form!)

    await waitFor(() => {
      const create = fetchSpy.mock.calls.find(([url, init]) => url === "/api/v1/app/epics" && init?.method === "POST")
      expect(JSON.parse(String(create?.[1]?.body))).not.toHaveProperty("start")
    })
  })

  it("does not offer create-and-start in edit mode", () => {
    renderForm("edit", formPayload({ id: 3, epic_path: "/epics/3" }))

    expect(screen.queryByRole("button", { name: "Create Epic & Start Implementing" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Save Epic" })).toBeInTheDocument()
  })
})
