import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { editorPayload, refusalPayload, runInspection, targetsPayload } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

type Call = { method: string; url: string; body: Record<string, unknown> | null }

// A fake server: `handlers` answer by "METHOD path-suffix"; every call is kept.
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

function renderAt(path: string) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

const dryRunQueued = () => jsonResponse({ run: { id: 77, state: "queued", trigger: "dry_run" } }, 202)

function dryRunInspection(state: "passed" | "failed") {
  return runInspection({
    run: { ...runInspection().run, id: 77, state, trigger: "dry_run", dry_run: true, monitor: null, version_number: null },
    run_again: { available: false, reason: "no_monitor", blocked_by_run_id: null }
  })
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorEditorPage", () => {
  const editHandlers = () => ({
    "GET /monitors/1/definition": () => jsonResponse(editorPayload()),
    "GET /monitors/targets": () => jsonResponse(targetsPayload()),
    "GET /monitors/shared_modules": () =>
      jsonResponse({ shared_modules: [{ id: 1, name: "helpers", description: null, version_number: 1, source: "" }], can_change: true })
  })

  it("loads the saved definition into steps, assertions and settings", async () => {
    mockServer(editHandlers())

    renderAt("/monitors/1/edit")

    expect(await screen.findByLabelText("Name")).toBeInTheDocument()
    expect(screen.getByLabelText("Name")).toHaveValue("checkout")
    expect(screen.getByLabelText("Interval (minutes)")).toHaveValue(5)
    const steps = screen.getByRole("list", { name: "Steps being edited" })
    expect(within(steps).getByLabelText("Step id")).toHaveValue("health")
    expect(
      within(steps)
        .getAllByLabelText("Assertion id")
        .map((input) => (input as HTMLInputElement).value)
    ).toEqual(["status_ok", "fast"])
    expect(screen.getByLabelText("helpers")).not.toBeChecked()
  })

  it("requires a dry run before a changed definition can be saved, and blocks the save after another edit", async () => {
    const calls = mockServer({
      ...editHandlers(),
      "POST /monitors/dry_run": dryRunQueued,
      "GET /monitors/runs/77": () => jsonResponse(dryRunInspection("passed")),
      "PATCH /monitors/1": () =>
        jsonResponse({
          monitor: editorPayload().monitor,
          version: { number: 3, approval_state: "not_required", pending: false, loosening: false, current: true, decision_reason: null },
          held_for_approval: false,
          changes: []
        })
    })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")
    const save = screen.getByRole("button", { name: "Save" })
    expect(save).toBeEnabled() // nothing changed yet: settings alone need no dry run

    fireEvent.click(screen.getByRole("button", { name: "Add assertion" }))
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled()
    expect(screen.getByText("A changed definition must pass a dry run before it can be saved.")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Dry run against the target" }))
    expect(await screen.findByRole("region", { name: "Dry run result" })).toBeInTheDocument()
    // The result uses the run inspector's layout: steps with outcomes and values.
    expect(within(screen.getByRole("region", { name: "Dry run result" })).getByText("Steps")).toBeInTheDocument()
    await waitFor(() => expect(screen.getByText("The dry run passed.")).toBeInTheDocument())
    expect(calls.find((call) => call.url.endsWith("/dry_run"))?.body).toMatchObject({ target_id: 1 })
    expect(screen.getByRole("button", { name: "Save" })).toBeEnabled()

    // Editing after the dry run makes it stale again.
    fireEvent.change(screen.getAllByLabelText("Assertion id").at(-1) as HTMLElement, { target: { value: "extra" } })
    expect(screen.getByText("The definition changed after the dry run. Run it again.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled()
  })

  it("saves a passed definition through the rule service endpoint and says when a loosening change is held", async () => {
    const calls = mockServer({
      ...editHandlers(),
      "POST /monitors/dry_run": dryRunQueued,
      "GET /monitors/runs/77": () => jsonResponse(dryRunInspection("passed")),
      "PATCH /monitors/1": () =>
        jsonResponse({
          monitor: editorPayload().monitor,
          version: { number: 3, approval_state: "pending", pending: true, loosening: true, current: false, decision_reason: null },
          held_for_approval: true,
          changes: []
        })
    })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")
    fireEvent.click(screen.getAllByRole("button", { name: "Remove assertion" })[1])
    fireEvent.click(screen.getByRole("button", { name: "Dry run against the target" }))
    await waitFor(() => expect(screen.getByText("The dry run passed.")).toBeInTheDocument())

    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    const notice = await screen.findByText(/It loosens a check, so it is pending/)
    expect(notice.closest("[data-saved]")).toHaveAttribute("data-saved", "pending")
    const patch = calls.find((call) => call.method === "PATCH")
    const definition = patch?.body?.definition as { steps: Array<{ assertions: Array<{ id: string }> }> }
    expect(definition.steps[0].assertions.map((assertion) => assertion.id)).toEqual(["status_ok"])
    expect(screen.getByRole("link", { name: "View the monitor" })).toHaveAttribute("href", "/monitors/1")
  })

  it("shows exactly the refusals the server sends, with their codes and paths", async () => {
    const refused = refusalPayload([
      { code: "dry_run_required", message: "A definition must pass a dry run first." },
      { code: "host_not_allowed", path: ["steps", "0", "config", "path"], message: "Host not allowed." }
    ])
    mockServer({ ...editHandlers(), "PATCH /monitors/1": () => jsonResponse(refused.body, refused.status) })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")

    fireEvent.change(screen.getByLabelText("Interval (minutes)"), { target: { value: "10" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    const list = await screen.findByRole("list", { name: "Reasons the change was refused" })
    expect(
      within(list)
        .getAllByRole("listitem")
        .map((item) => item.getAttribute("data-refusal-code"))
    ).toEqual(["dry_run_required", "host_not_allowed"])
    expect(within(list).getByText("steps.0.config.path")).toBeInTheDocument()
    expect(within(list).getByText(/Host not allowed/)).toBeInTheDocument()
  })

  it("does not send a definition that is not valid JSON, and names the step", async () => {
    const calls = mockServer(editHandlers())
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")

    fireEvent.change(screen.getAllByLabelText("Config (JSON)")[0], { target: { value: "{ not json" } })

    expect(screen.getByRole("list", { name: "Problems in the form" })).toHaveTextContent("The config of step health is not a JSON object.")
    expect(screen.getByRole("button", { name: "Dry run against the target" })).toBeDisabled()
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled()
    expect(calls.some((call) => call.method !== "GET")).toBe(false)
  })

  it("edits a script step's source in its own field and keeps the shared modules selection", async () => {
    const payload = editorPayload({
      definition: {
        steps: [{ id: "custom", type: "script", config: { source: "export default async () => {}", timeout_ms: 5000 }, assertions: [], extracts: [] }],
        teardown: [],
        modules: [{ name: "helpers" }]
      }
    })
    const calls = mockServer({ ...editHandlers(), "GET /monitors/1/definition": () => jsonResponse(payload), "POST /monitors/dry_run": dryRunQueued })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")

    expect(screen.getByLabelText("helpers")).toBeChecked()
    expect(screen.getByLabelText("Config (JSON)")).toHaveValue(JSON.stringify({ timeout_ms: 5000 }, null, 2))
    fireEvent.change(screen.getByLabelText("Script source (TypeScript)"), { target: { value: "export default async () => 1" } })
    fireEvent.click(screen.getByRole("button", { name: "Dry run against the target" }))

    await waitFor(() => expect(calls.some((call) => call.url.endsWith("/dry_run"))).toBe(true))
    const body = calls.find((call) => call.url.endsWith("/dry_run"))?.body as {
      definition: { steps: Array<{ config: Record<string, unknown> }>; modules: unknown }
    }
    expect(body.definition.steps[0].config).toEqual({ timeout_ms: 5000, source: "export default async () => 1" })
    expect(body.definition.modules).toEqual([{ name: "helpers" }])
  })

  it("creates a monitor only after its dry run passed", async () => {
    const calls = mockServer({
      "GET /monitors/targets": () => jsonResponse(targetsPayload()),
      "GET /monitors/shared_modules": () => jsonResponse({ shared_modules: [], can_change: true }),
      "POST /monitors/dry_run": dryRunQueued,
      "GET /monitors/runs/77": () => jsonResponse(dryRunInspection("passed")),
      "POST /api/v1/app/monitors": () =>
        jsonResponse(
          {
            monitor: { ...editorPayload().monitor, id: 9 },
            version: { number: 1, approval_state: "not_required", pending: false, loosening: false, current: true, decision_reason: null },
            held_for_approval: false,
            changes: []
          },
          201
        )
    })
    renderAt("/monitors/new")
    expect(await screen.findByLabelText("Name")).toBeInTheDocument()

    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "login" } })
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled()
    fireEvent.click(screen.getByRole("button", { name: "Dry run against the target" }))
    await waitFor(() => expect(screen.getByText("The dry run passed.")).toBeInTheDocument())
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    expect(await screen.findByText("Saved as version 1, which is now current.")).toBeInTheDocument()
    expect(calls.find((call) => call.method === "POST" && call.url.endsWith("/api/v1/app/monitors"))?.body).toMatchObject({ name: "login", target_id: 1 })
    expect(screen.getByRole("link", { name: "View the monitor" })).toHaveAttribute("href", "/monitors/9")
  })

  it("shows a dry run that failed in the run layout and keeps save blocked", async () => {
    mockServer({
      ...editHandlers(),
      "POST /monitors/dry_run": dryRunQueued,
      "GET /monitors/runs/77": () => jsonResponse(dryRunInspection("failed"))
    })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")
    fireEvent.click(screen.getByRole("button", { name: "Add assertion" }))

    fireEvent.click(screen.getByRole("button", { name: "Dry run against the target" }))

    expect(await screen.findByRole("region", { name: "Dry run result" })).toBeInTheDocument()
    await waitFor(() => expect(screen.getByText("The dry run has not passed yet.")).toBeInTheDocument())
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled()
  })

  it("is read-only for someone who is not an operator", async () => {
    mockServer({ ...editHandlers(), "GET /monitors/1/definition": () => jsonResponse(editorPayload({ can_change: false })) })
    renderAt("/monitors/1/edit")

    expect(await screen.findByText(/Only an operator can change monitors/)).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled()
    expect(screen.getByRole("button", { name: "Dry run against the target" })).toBeDisabled()
  })
})
