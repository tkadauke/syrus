import { QueryClient, QueryClientProvider, useQuery } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import { reviewPath } from "../api/checkActions"
import { diffPayload, editorOptions, editorState, runInspection, runSummary, targetRecord, versionsPayload } from "../monitorsFixtures"
import MonitorsPage from "../routes/MonitorsPage"
import provider from "./checks"

const current = { type: "monitor", id: "1", revision: "selected" }
const record = { parent: current, label: "Checkout · East", monitor_id: 1, target_id: 1 }
const rows = provider.commands({ ...scope, current, selection: [] }).map(({ key }) => ({ key, disabled: null }))

afterEach(() => vi.restoreAllMocks())

function setup() {
  const h = actionHarness(provider)
  onTestFinished(h.dispose)
  h.context.publish({ current })
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const path = String(input)
    if (path.endsWith("/discover")) return jsonResponse({ rows, failed: false })
    if (path.endsWith("/lookup")) return jsonResponse({ rows: [{ ...current, label: record.label }], failed: false })
    return jsonResponse(record)
  })
  return { ...h, fetch }
}

it("covers each monitor and alert inventory entry with its operator label and review flow", async () => {
  const { search } = setup()
  const commands = (await search()).sort((a, b) => a.inventory[0] - b.inventory[0])
  expect(commands.flatMap((row) => row.inventory)).toEqual(Array.from({ length: 24 }, (_, i) => i + 310))
  expect(commands.map((row) => row.label)).toEqual([
    "New monitor",
    "Edit monitor",
    "Dry run",
    "Run now",
    "Disable monitor",
    "Enable monitor",
    "Disable step",
    "Enable step",
    "Repeat run",
    "Download artifact",
    "Compare versions",
    "Approve version",
    "Reject version",
    "Deploy monitor target",
    "New module",
    "Edit module",
    "New target",
    "Edit target",
    "New template",
    "Edit template",
    "Acknowledge",
    "Investigate",
    "Accept investigation",
    "Reject investigation"
  ])
  expect(commands.filter((row) => row.inventory[0] >= 330)).toSatisfy((alerts: typeof commands) => alerts.every((row) => row.group === "Alert"))
  expect(commands.find((row) => row.key === "deploy")?.flow).toBe("protected")
})

it("never launches a cancelled or retired run and rechecks an explicit choice before execution", async () => {
  const { client, search, signal, context, fetch } = setup()
  const review = client.prepare((await search("Run now"))[0])!
  await review.execute(false)
  context.update({ ...scope, plugins: [] })
  await review.execute(true)
  expect(await search()).toEqual([])
  expect(fetch.mock.calls.every(([url]) => String(url).endsWith("/discover"))).toBe(true)
  context.update(scope)
  const [row] = await search("Run now")
  expect(row.target).toBe("explicit")
  expect(client.prepare(row)).toBeUndefined()
  const [choice] = await client.lookup(row, "", signal)
  expect(await client.prepare(row, undefined, choice)?.execute(true)).toMatchObject({ status: "completed", invalidate: ["monitors"] })
  const write = fetch.mock.calls.find(([url]) => String(url).endsWith("/1/run_now"))
  expect(JSON.parse(String(write?.[1]?.body))).toEqual({ monitor_action: { account: 1, key: "run_now", target: current } })
})

it("does not follow a stale preview into a write", async () => {
  const { client, search, fetch } = setup()
  const [row] = await search("Run now")
  fetch.mockResolvedValueOnce(new Response(JSON.stringify({ error: { code: "stale_action", message: "Choose again" } }), { status: 409 }))
  expect(await client.prepare(row)?.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/run_now"))).toBe(false)
})

it("requests a banner refresh when the palette collects the acknowledgement reason", async () => {
  const { client, context, search } = setup()
  context.publish({ current, focus: { type: "monitor_alert", id: "1:12", revision: "open" } })
  const [row] = await search("Acknowledge")
  const result = await client.prepare(row, { reason: "Investigating" })?.execute(true)
  expect(result).toMatchObject({ status: "completed", invalidate: expect.arrayContaining(["monitors", "bootstrap"]) })
})

it("refreshes the system warning and cached failure after acknowledgement", async () => {
  let acknowledged = false
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).endsWith("/1/failures/12/acknowledge")) acknowledged = true
    return jsonResponse({ ...record, child: "12" })
  })
  function Status() {
    const banner = useQuery({ queryKey: ["bootstrap"], queryFn: async () => !acknowledged, staleTime: Infinity })
    const failure = useQuery({ queryKey: ["monitors", "monitor", 1], queryFn: async () => acknowledged, staleTime: Infinity })
    return (
      <>
        {banner.data && <div>Unacknowledged failure</div>}
        {failure.data && <div>Failure acknowledged</div>}
      </>
    )
  }
  const target = { type: "monitor_alert", id: "1:12", revision: "open" }
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[reviewPath({ key: "acknowledge", account: 1, target })]}>
        <Status />
        <Routes>
          <Route path="/monitors" element={<MonitorsPage />} />
          <Route path="/monitors/1" element={<div>Monitor detail</div>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  await screen.findByText("Unacknowledged failure")
  fireEvent.change(await screen.findByLabelText("Reason"), { target: { value: "Investigating" } })
  fireEvent.click(screen.getByRole("button", { name: "Acknowledge" }))
  await screen.findByText("Monitor detail")
  expect(screen.queryByText("Unacknowledged failure")).toBeNull()
  expect(await screen.findByText("Failure acknowledged")).toBeInTheDocument()
})

function renderReview(key: string) {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const path = String(input)
    if (path.endsWith("/versions")) return jsonResponse(versionsPayload())
    if (path.includes("/diff?")) return jsonResponse(diffPayload())
    if (path.endsWith("/modules")) return jsonResponse({ modules: [{ id: 12, name: "helpers", source: "export const value = 2" }] })
    if (path.endsWith("/targets")) return jsonResponse({ targets: [targetRecord({ id: 2, name: "other" }), targetRecord()], credentials: [], repositories: [] })
    if (path.endsWith("/templates"))
      return jsonResponse({
        templates: [
          {
            id: 5,
            name: "Regional health",
            version_number: 7,
            template_revision: "reviewed",
            variable_names: ["region"],
            definition: {},
            monitors: [
              { id: 1, name: "Checkout", variables: { region: "east" } },
              { id: 2, name: "Payments", variables: { region: "west" } }
            ]
          }
        ]
      })
    if (path.endsWith("/options")) return jsonResponse(editorOptions())
    if (path.endsWith("/definition")) return jsonResponse(editorState({ monitor: { ...editorState().monitor, action_target: current } }))
    if (path.endsWith("/dry_run")) return jsonResponse({ run: runSummary() })
    if (path.includes("/runs/")) return jsonResponse(runInspection())
    if (path.endsWith("/deploys")) return jsonResponse({ recorded: true })
    if (path.endsWith("/disable")) return jsonResponse({ held_for_approval: true })
    return jsonResponse({ ...record, child: "12", template_id: 5 })
  })
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[reviewPath({ key, account: 1, target: current })]}>
        <Routes>
          <Route path="/monitors" element={<MonitorsPage />} />
          <Route path="/monitors/1" element={<div>Monitor detail</div>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return fetch
}

it("runs the dry-only editor against the selected target without a live launch or save", async () => {
  const fetch = renderReview("dry_run")
  const button = await screen.findByRole("button", { name: "Run dry run" })
  expect(screen.queryByRole("button", { name: "Save changes" })).toBeNull()
  fireEvent.click(button)
  await screen.findByRole("heading", { name: "Dry run result" })
  const writes = fetch.mock.calls.filter(([url, init]) => init?.method === "POST" && !String(url).endsWith("/action_preview"))
  expect(writes.map(([url]) => url)).toEqual(["/api/v1/app/monitors/dry_run"])
  expect(JSON.parse(String(writes[0][1]?.body))).toMatchObject({ target_id: 1, definition: { steps: [{ id: "health" }] } })
})

it("lets the operator back out of a reasoned disable without sending it", async () => {
  const fetch = renderReview("disable_monitor")
  fireEvent.change(await screen.findByLabelText("Reason"), { target: { value: "Maintenance" } })
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  await screen.findByText("Monitor detail")
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/disable"))).toBe(false)
})

it("announces only the reviewed target and keeps the admin token out of the request body", async () => {
  const fetch = renderReview("deploy")
  await screen.findByText(record.label)
  fireEvent.change(screen.getByLabelText("Deployed revision"), { target: { value: "revision-two" } })
  fireEvent.change(screen.getByLabelText("Your administrator API token"), { target: { value: "example-token" } })
  fireEvent.click(screen.getByRole("button", { name: "Announce deployment" }))
  await waitFor(() => expect(screen.getByText("Deployment recorded.")).toBeInTheDocument())
  const request = fetch.mock.calls.find(([url]) => url === "/api/v1/admin/monitors/targets/1/deploys")![1]!
  expect(request.headers).toMatchObject({ Authorization: "Bearer example-token" })
  expect(JSON.parse(String(request.body))).toEqual({ revision: "revision-two", monitor_action: { key: "deploy", account: 1, target: current } })
})

it("captures only the reviewed reason and expiry, refusing target overrides", async () => {
  const { search, client, fetch } = setup()
  const [row] = await search("Disable monitor")
  const input = { reason: "Maintenance", until: "2030-01-01T12:00:00Z" }
  expect(() => client.prepare(row, { ...input, target_id: 2 })).toThrow()
  const prepared = client.prepare(row, input)!
  input.reason = "Changed after review"
  await prepared.execute(true)
  const write = fetch.mock.calls.find(([url]) => String(url).endsWith("/1/disable"))
  expect(JSON.parse(String(write?.[1]?.body))).toMatchObject({ reason: "Maintenance", until: input.until, monitor_action: { target: current } })
})

it.each([
  ["new_module", "New shared module"],
  ["edit_module", "Edit module helpers"],
  ["new_target", "New target"],
  ["edit_target", "Edit target staging"]
])("opens the scoped %s form without writing", async (key, name) => {
  const fetch = renderReview(key)
  expect(await screen.findByRole("form", { name })).toBeInTheDocument()
  expect(fetch.mock.calls.filter(([url, init]) => init?.method === "POST" && !String(url).endsWith("/action_preview"))).toEqual([])
})

it.each([
  ["new_template", ""],
  ["edit_template", "region"]
])("opens the %s variable editor", async (key, value) => {
  renderReview(key)
  expect(await screen.findByLabelText("Variables (comma-separated)")).toHaveValue(value)
})

it("identifies the reviewed template and every affected monitor before saving", async () => {
  renderReview("edit_template")
  await screen.findByRole("button", { name: "Save template" })
  expect(screen.getByRole("heading", { name: /Regional health.*Version 7/ })).toBeVisible()
  expect(screen.getByText(/Saving a change creates a new version of every monitor/)).toBeVisible()
  const affected = within(screen.getByRole("group", { name: /Affected monitors/ }))
  expect(affected.getByText("Checkout")).toBeVisible()
  expect(affected.getByText("Payments")).toBeVisible()
  fireEvent.change(screen.getByLabelText("Variables (comma-separated)"), { target: { value: "" } })
  expect(affected.getByText("Payments")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(await screen.findByText("Monitor detail")).toBeVisible()
})

it("submits the member revision shown in the template editor", async () => {
  const fetch = renderReview("edit_template")
  fireEvent.click(await screen.findByRole("button", { name: "Save template" }))
  await screen.findByText("Monitor detail")
  const write = fetch.mock.calls.find(([url]) => String(url).endsWith("/templates/5"))
  expect(JSON.parse(String(write?.[1]?.body))).toMatchObject({ monitor_action: { template_revision: "reviewed" } })
})

it("compares versions of this monitor without embedding decision controls", async () => {
  renderReview("compare_versions")
  await screen.findByRole("group", { name: "Compare versions" })
  expect(screen.queryByRole("button", { name: /Approve version/ })).toBeNull()
})

it("binds a repeat to the inspected run and an alert decision to the focused failure", async () => {
  const { search, context, client } = setup()
  for (const [label, type] of [
    ["Repeat run", "monitor_run"],
    ["Reject investigation", "monitor_alert"]
  ]) {
    const focus = { type, id: "1:23", revision: "focused" }
    context.publish({ current, focus })
    const [row] = await search(label)
    const prepared = client.prepare(row)!
    expect(prepared.targets).toEqual([focus])
    context.publish({ current, focus: { ...focus, revision: "changed" } })
    expect(await prepared.execute(true)).toBeUndefined()
  }
})
