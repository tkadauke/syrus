import { useAdminDestination } from "@app/components/settingsSearch/useSettingDestination"
import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { editorOptions, editorState, runInspection, runSummary } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

type Handler = (url: string, init?: RequestInit) => Response | undefined

function LinkedEditor() {
  const { pathname } = useLocation()
  const { content } = useAdminDestination(
    [
      {
        scope: "admin",
        id: "monitors.index",
        label: "Monitors",
        to: "/admin/monitors",
        fields: [{ id: "monitor-1-schedule_after_deploy", label: "after each deploy", to: "/admin/monitors/1/edit" }]
      }
    ],
    pathname
  )
  return (
    <div ref={content}>
      <MonitorsPage />
    </div>
  )
}

function renderAt(path: string, page = <MonitorsPage />) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>{page}</MemoryRouter>
    </QueryClientProvider>
  )
}

function mockApi(handler: Handler = () => undefined, runState: "running" | "passed" | "failed" = "passed") {
  return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    const custom = handler(url, init)
    if (custom) return Promise.resolve(custom)
    if (url.endsWith("/options")) return Promise.resolve(jsonResponse(editorOptions()))
    if (url.endsWith("/definition")) return Promise.resolve(jsonResponse(editorState()))
    if (url.includes("/runs/")) {
      const inspection = runInspection()
      inspection.run.state = runState
      inspection.run.dry_run = true
      inspection.run.monitor = null
      return Promise.resolve(jsonResponse(inspection))
    }
    return Promise.resolve(jsonResponse({}))
  })
}

function posted(spy: ReturnType<typeof mockApi>, suffix: string, method = "POST") {
  return spy.mock.calls.filter(([url, init]) => String(url).endsWith(suffix) && init?.method === method)
}

function body(call: unknown[]) {
  return JSON.parse(String((call[1] as RequestInit).body))
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorEditorPage", () => {
  it("loads the current definition into the editor", async () => {
    mockApi()

    renderAt("/monitors/1/edit")

    expect(await screen.findByRole("heading", { name: "Edit monitor" })).toBeInTheDocument()
    expect(await screen.findByLabelText("Name")).toHaveValue("checkout")
    expect(screen.getByLabelText("Name")).toBeDisabled()
    const steps = screen.getByRole("list", { name: "Steps" })
    expect(within(steps).getByLabelText("Step id (health)")).toHaveValue("health")
    expect((within(steps).getByLabelText("Assertion 2 of step health") as HTMLTextAreaElement).value).toContain('"max_ms": 800')
    expect(screen.getByLabelText("Notification channels (comma separated)")).toHaveValue("ops")
  })

  it("keeps Save disabled until a dry run of the exact definition has passed", async () => {
    const spy = mockApi((url, init) => (url.endsWith("/dry_run") && init?.method === "POST" ? jsonResponse({ run: runSummary({ id: 77 }) }, 201) : undefined))
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")

    fireEvent.change(screen.getByLabelText("Assertion 2 of step health"), { target: { value: JSON.stringify({ id: "fast", type: "latency", max_ms: 500 }) } })

    const save = screen.getByRole("button", { name: "Save changes" })
    expect(save).toBeDisabled()
    expect(screen.getByText(/A dry run against the target must pass/)).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Run dry run" }))

    await waitFor(() => expect(posted(spy, "/dry_run")).toHaveLength(1))
    expect(body(posted(spy, "/dry_run")[0]).target_id).toBe(1)
    expect(body(posted(spy, "/dry_run")[0]).definition.steps[0].assertions[1]).toEqual({ id: "fast", type: "latency", max_ms: 500 })
    // The result appears in the run inspector's layout.
    const result = await screen.findByRole("region", { name: "Dry run result" })
    expect(await within(result).findByText(/The dry run passed/)).toBeInTheDocument()
    await waitFor(() => expect(screen.getByRole("button", { name: "Save changes" })).toBeEnabled())

    // Any later change to the definition invalidates the dry run.
    fireEvent.change(screen.getByLabelText("Assertion 2 of step health"), { target: { value: JSON.stringify({ id: "fast", type: "latency", max_ms: 400 }) } })
    expect(screen.getByRole("button", { name: "Save changes" })).toBeDisabled()
    expect(screen.queryByRole("region", { name: "Dry run result" })).not.toBeInTheDocument()
  })

  it("focuses the linked schedule in the loaded admin editor and marks each editable setting once", async () => {
    mockApi()
    renderAt("/admin/monitors/1/edit#monitor-1-schedule_after_deploy", <LinkedEditor />)
    const schedule = await screen.findByLabelText("after each deploy")
    await waitFor(() => expect(schedule.closest("label")).toHaveFocus())
    const section = schedule.closest("section")!
    const fields = Array.from(section.querySelectorAll("input:enabled, select:enabled"), (control) =>
      control.closest("[data-setting]")?.getAttribute("data-setting")
    )
    expect(fields.sort()).toEqual([
      "monitor-1-editor_channels",
      "monitor-1-fact_alert_policy",
      "monitor-1-fact_product_regression",
      "monitor-1-interval_label",
      "monitor-1-schedule_after_deploy"
    ])
  })

  it("does not hold up a settings-only change for a dry run and sends no definition", async () => {
    const spy = mockApi((url, init) =>
      init?.method === "PATCH" ? jsonResponse({ monitor_id: 1, version: null, held_for_approval: false, changes: [] }) : undefined
    )
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")

    fireEvent.change(screen.getByLabelText(/Interval in minutes/), { target: { value: "15" } })
    fireEvent.click(screen.getByRole("button", { name: "Save changes" }))

    await waitFor(() => expect(posted(spy, "/monitors/1", "PATCH")).toHaveLength(1))
    const sent = body(posted(spy, "/monitors/1", "PATCH")[0])
    expect(sent.settings).toMatchObject({ interval_minutes: 15, notification_channels: ["ops"] })
    expect(sent).not.toHaveProperty("definition")
  })

  it("shows the server's typed refusals at their paths and keeps the draft", async () => {
    mockApi((url, init) => {
      if (url.endsWith("/dry_run") && init?.method === "POST") return jsonResponse({ run: runSummary({ id: 5 }) }, 201)
      if (init?.method === "PATCH") {
        return jsonResponse(
          {
            error: {
              code: "dry_run_required",
              message: "The definition has not passed a dry run.",
              issues: [{ code: "dry_run_required", path: [], fields: { latest: "none" }, message: "The definition has not passed a dry run." }]
            }
          },
          422
        )
      }
      return undefined
    })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")
    fireEvent.change(screen.getByLabelText("Assertion 2 of step health"), { target: { value: JSON.stringify({ id: "fast", type: "latency", max_ms: 500 }) } })
    fireEvent.click(screen.getByRole("button", { name: "Run dry run" }))
    await waitFor(() => expect(screen.getByRole("button", { name: "Save changes" })).toBeEnabled())

    fireEvent.click(screen.getByRole("button", { name: "Save changes" }))

    const refusals = await screen.findByRole("list", { name: "Reasons for the refusal" })
    expect(within(refusals).getByText("The definition has not passed a dry run.")).toBeInTheDocument()
    expect(within(refusals).getByRole("listitem")).toHaveAttribute("data-refusal-code", "dry_run_required")
    expect((screen.getByLabelText("Assertion 2 of step health") as HTMLTextAreaElement).value).toContain("500")
  })

  it("shows a loosening save as held for approval instead of leaving the editor", async () => {
    mockApi((url, init) => {
      if (url.endsWith("/dry_run") && init?.method === "POST") return jsonResponse({ run: runSummary({ id: 5 }) }, 201)
      if (init?.method === "PATCH") {
        return jsonResponse({
          monitor_id: 1,
          version: { number: 4, approval_state: "pending", pending: true, loosening: true, current: false },
          held_for_approval: true,
          changes: [
            { kind: "assertion_removed", section: "steps", step_id: "health", assertion_id: "fast", loosening: true, before: { id: "fast" }, after: null }
          ]
        })
      }
      return undefined
    })
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")
    fireEvent.click(screen.getByRole("button", { name: "Remove assertion 2 of step health" }))
    fireEvent.click(screen.getByRole("button", { name: "Run dry run" }))
    await waitFor(() => expect(screen.getByRole("button", { name: "Save changes" })).toBeEnabled())

    fireEvent.click(screen.getByRole("button", { name: "Save changes" }))

    const notice = await screen.findByRole("status")
    expect(within(notice).getByText("Version 4 is saved and waiting for approval")).toBeInTheDocument()
    expect(within(notice).getByText("Assertion removed")).toBeInTheDocument()
    expect(within(notice).getByText("Loosening")).toBeInTheDocument()
    expect(within(notice).getByRole("link", { name: "Open the monitor to approve or reject it" })).toHaveAttribute("href", "/monitors/1")
  })

  it("will not send a step whose config is not valid JSON and says which one", async () => {
    const spy = mockApi()
    renderAt("/monitors/1/edit")
    await screen.findByLabelText("Name")

    fireEvent.change(screen.getByLabelText("Config (JSON) (health)"), { target: { value: "{ oops" } })

    expect(screen.getByText("Step health: the config is not a valid JSON object.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Run dry run" })).toBeDisabled()
    expect(screen.getByRole("button", { name: "Save changes" })).toBeDisabled()
    expect(posted(spy, "/dry_run")).toHaveLength(0)
  })

  it("creates a monitor: add a step, an assertion and a script, dry run, then create", async () => {
    const spy = mockApi((url, init) => {
      if (url.endsWith("/dry_run") && init?.method === "POST") return jsonResponse({ run: runSummary({ id: 9 }) }, 201)
      if (url.endsWith("/api/v1/app/monitors") && init?.method === "POST") {
        return jsonResponse(
          {
            monitor_id: 12,
            version: { number: 1, approval_state: "not_required", pending: false, loosening: false, current: true },
            held_for_approval: false,
            changes: []
          },
          201
        )
      }
      return undefined
    })
    renderAt("/monitors/new")
    await screen.findByLabelText("Name")
    expect(screen.getByRole("button", { name: "Create monitor" })).toBeDisabled()

    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "orders" } })
    fireEvent.click(screen.getByRole("button", { name: "Add step" }))
    expect(await screen.findByLabelText("Step id (step_1)")).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Type (step_1)"), { target: { value: "script" } })
    fireEvent.change(screen.getByLabelText("Script source (TypeScript) (step_1)"), { target: { value: "export default async (ctx) => { ctx.log('hi') }" } })
    fireEvent.change(screen.getByLabelText("Add assertion (step_1)"), { target: { value: "latency" } })
    fireEvent.click(screen.getByRole("button", { name: "Run dry run" }))
    await waitFor(() => expect(screen.getByRole("button", { name: "Create monitor" })).toBeEnabled())
    fireEvent.click(screen.getByRole("button", { name: "Create monitor" }))

    await waitFor(() => expect(posted(spy, "/api/v1/app/monitors")).toHaveLength(1))
    const sent = body(posted(spy, "/api/v1/app/monitors")[0])
    expect(sent).toMatchObject({ name: "orders", target_id: 1 })
    expect(sent.definition.steps[0]).toMatchObject({
      id: "step_1",
      type: "script",
      config: { source: expect.stringContaining("ctx.log") },
      assertions: [{ id: "check_1", type: "latency" }]
    })
  })
})
