import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { cleanup, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import { bootstrapPayload } from "../test/app/bootstrap"
import { App } from "./App"
import "./JobDetail"
import "./RepositoryDocuments"

vi.mock("@rails/actioncable", async () => (await import("../test/app/appMocks")).actionCableModule())

function open(path: string) {
  const script = document.createElement("script")
  script.id = "syrus-bootstrap-data"
  script.type = "application/json"
  script.textContent = JSON.stringify(bootstrapPayload())
  document.body.appendChild(script)
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[`/app-shell${path}`]}>
        <App />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("read-only navigation links on reload", () => {
  afterEach(() => {
    cleanup()
    document.getElementById("syrus-bootstrap-data")?.remove()
    vi.restoreAllMocks()
  })

  it("loads the single document without list state or write controls", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input) !== "/api/v1/app/repositories/2/documents/31") return new Response(null, { status: 404 })
      return jsonResponse({
        repository: { id: 2, slug: "acme/widgets", repository_path: "/repositories/2" },
        document: { id: 31, title: "Release notes", filename: "plan.md", created_at: "2026-01-01T00:00:00Z" }
      })
    })
    open("/repositories/2/documents/31")
    expect(await screen.findByText("Release notes")).toBeInTheDocument()
    expect(screen.getByText("plan.md")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Delete" })).not.toBeInTheDocument()
  })

  it("hides server diagnostics when a document link is unavailable", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async () =>
      jsonResponse({ error: { code: "not_found", message: "Couldn't find Document WHERE documents.attachable_id = ?" } }, 404)
    )
    open("/repositories/2/documents/99")
    expect(await screen.findByText("This document is unavailable.")).toBeInTheDocument()
    expect(screen.queryByText(/attachable_id/)).not.toBeInTheDocument()
  })

  it("loads the requested Run with its parent context and a prefixed Job link", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input) !== "/api/v1/app/jobs/7/runs/23") return new Response(null, { status: 404 })
      return jsonResponse({ id: 23, job_id: 7, workflow_id: 12, job_title: "Ship widgets", state: "running" })
    })
    open("/jobs/7/runs/23")
    expect((await screen.findByText("Run #23")).closest("main")).toHaveClass("px-[var(--space-page-x)]", "py-[var(--space-page-y)]")
    expect(screen.getByText("WF-12")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /Ship widgets/ })).toHaveAttribute("href", "/app-shell/jobs/7")
  })

  it("reports an unavailable Run without opening another attempt", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(new Response(null, { status: 404 }))
    open("/jobs/7/runs/99")
    expect(await screen.findByText("This Run is unavailable.")).toBeInTheDocument()
  })
})
