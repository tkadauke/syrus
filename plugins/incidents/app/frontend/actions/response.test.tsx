import "@app/builtInPluginContributions"
import { useEffect } from "react"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { ActionClient } from "@app/actions/client"
import type { ChatPayload } from "@app/api/chats"
import LinkedIncidents from "../workspaceTabs/LinkedIncidents"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import { ActionHost } from "../ActionHost"
import provider from "./response"

const current = { type: "incident", id: "INC-8", revision: "v1" }
const message = { type: "incidentMessage", id: "INC-8:47:9", revision: "preview" }
const link = { type: "incidentLink", id: "11", revision: "v1" }
const incident = {
  display_id: current.id,
  action_revision: "v1",
  title: "Slow builds",
  repositories: [],
  level: "L3",
  response: { responding: true, state: "active", fields: {}, revision: "response", readers: 3 }
}
const actor = { user_id: 1, actor_kind: "human", created_at: "2026-01-02T00:00:00Z" }
const version = { id: 12, fields: { lesson: "Bound retries" }, actor, rationale: "Saturation", evidence: "Metrics" }

afterEach(() => {
  vi.restoreAllMocks()
  resetApiClientStateForTests()
})

function setup(id: number, options: { explicit?: boolean; stale?: boolean; noGroups?: boolean } = {}) {
  const h = actionHarness(provider)
  onTestFinished(h.dispose)
  const focus = id === 71 ? message : link
  if (options.explicit) h.context.update({ ...scope, route: "/other" })
  else h.context.publish({ current, focus })
  const commands = provider.commands(h.context.snapshot())
  const writes: { url: string; body: Record<string, unknown> }[] = []
  const clipboard = vi.fn()
  const previous = Object.getOwnPropertyDescriptor(navigator, "clipboard")
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: clipboard } })
  onTestFinished(() => {
    if (previous) Object.defineProperty(navigator, "clipboard", previous)
    else Reflect.deleteProperty(navigator, "clipboard")
  })
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    if (url.endsWith("/discover")) return jsonResponse({ failed: false, rows: commands.map(({ key }) => ({ key, disabled: null })) })
    if (url.endsWith("/lookup")) return jsonResponse({ failed: false, rows: [{ ...current, label: "Slow builds" }] })
    if (url.endsWith("?source=1")) return jsonResponse({ incident })
    if (url.endsWith("/preview"))
      return jsonResponse({
        destination: current.id,
        readers: 3,
        outside_chat: 1,
        revision: options.stale ? "changed" : "preview",
        body: "Selected screenshot"
      })
    if (url.endsWith("/preview_attachment")) return jsonResponse({ display_id: current.id, revision: "proof", readers: 3 })
    if (init?.method === "POST") {
      writes.push({ url, body: init.body instanceof FormData ? Object.fromEntries(init.body) : JSON.parse(String(init.body)) })
      return jsonResponse({ request_id: 20 })
    }
    if (url.endsWith("/options")) return jsonResponse({ repositories: [{ id: 2, slug: "org/web" }], user_id: 1 })
    if (url.endsWith("/work"))
      return jsonResponse({
        responding: true,
        relations: { job: ["evidence"] },
        incoming: [],
        owners: [],
        follow_ups: [],
        links: [{ id: 11, author: actor, relationship: "evidence", target_type: "job", target: { title: "Deploy log", path: "/jobs/5" } }]
      })
    if (url.endsWith("/participants"))
      return jsonResponse({ responding: id !== 344, responders: [], handovers: [], invitation: id === 344 ? { id: 17, from: 2 } : undefined })
    if (url.endsWith("/chat")) return jsonResponse({ groups: options.noGroups ? [] : [[7, "Responders"]], members: [] })
    if (url.endsWith("/messages")) return jsonResponse({ messages: [{ id: 47, excerpt: "Canary failed", images: [] }] })
    if (url.endsWith("/media")) return jsonResponse({ items: [{ id: 3, filename: "trace.log", content_type: "text/plain", byte_size: 128 }] })
    if (url.endsWith("/review"))
      return jsonResponse({
        revision: "review",
        current_id: 12,
        editable: true,
        versions: [version],
        choices: [],
        required: ["lesson"],
        planned: true,
        follow_ups: [],
        owners: [],
        suggestions: []
      })
    if (url.includes("reviewable=1"))
      return jsonResponse({ decisions: [{ id: 32, action: "resolve", requester: actor, proposal: { verification: "Probe OK" }, can_decide: true }] })
    if (url.endsWith("incident_preferences")) return jsonResponse({ repositories: [], repository_ids: [], levels: [], channels: [] })
    return jsonResponse({}, 404)
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        <ActionHost />
      </MemoryRouter>
    </QueryClientProvider>
  )
  async function prepare() {
    const row = (await h.search()).find((row) => row.inventory.includes(id))!
    const choice = row.target === "explicit" ? (await h.client.lookup(row, "Slow", h.signal))[0] : undefined
    return h.client.prepare(row, undefined, choice)!
  }
  async function open() {
    const prepared = await prepare()
    await act(async () => {
      expect(await prepared.execute(true)).toMatchObject({ status: "handoff" })
    })
  }
  return { ...h, prepare, open, writes, clipboard }
}

it("covers the assigned inventory exactly once across the two focus contexts", async () => {
  const { search, context } = setup(71)
  const rows = await search()
  expect(rows.find((row) => row.inventory.includes(71))).toMatchObject({ group: "Message", label: "Promote to incident evidence", flow: "form-confirmation" })
  context.publish({ focus: link })
  const others = await search()
  expect(others.some((row) => row.inventory.includes(71))).toBe(false)
  expect(others.flatMap((row) => row.inventory).sort((a, b) => a - b)).toEqual(Array.from({ length: 21 }, (_, i) => 334 + i))
})

it.each([
  [334, "org/web"],
  [335, "Observed symptoms"],
  [336, "Add link"],
  [337, "Unlink"],
  [338, "Preventive work"],
  [339, "Responders"],
  [340, "Canary failed"],
  [341, "Caption"],
  [342, "Download trace.log"],
  [343, "Record event"],
  [344, "Decline"],
  [345, "Response team"],
  [346, "Preview evidence"],
  [347, "Merge duplicate"],
  [348, "Probe OK"],
  [349, "Save draft"],
  [350, "Request sign-off for draft #12"],
  [351, "Save notifications"],
  [354, "Verification"]
] as const)("opens workflow %i without writing on dismissal", async (id, control) => {
  const { open, writes } = setup(id)
  await open()
  expect((await screen.findAllByText(control, { exact: false }))[0]).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Close" }))
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it.each([352, 353])("copies only the picked incident for %i and retires stale targets", async (id) => {
  const { prepare, clipboard, context, search } = setup(id, { explicit: true })
  await (await prepare()).execute()
  expect(clipboard).toHaveBeenCalledWith(id === 352 ? "INC-8" : window.location.origin + "/incidents/INC-8?source=1")
  const stale = await prepare()
  clipboard.mockClear()
  context.update({ ...scope, plugins: [] })
  expect(await stale.execute()).toBeUndefined()
  expect(clipboard).not.toHaveBeenCalled()
  expect(await search()).toEqual([])
})

it("keeps the selected message, attachment and audience revision through confirmation", async () => {
  const { prepare, writes } = setup(71)
  const prepared = await prepare()
  expect(await prepared.execute()).toBeUndefined()
  await act(async () => {
    await prepared.execute(true)
  })
  expect(await screen.findByText(/1 outside the chat/)).toBeVisible()
  expect(writes).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Confirm and share" }))
  await waitFor(() =>
    expect(writes).toContainEqual({
      url: "/api/v1/app/incidents/INC-8/chat/promote",
      body: { confirmed: true, message_id: 47, attachment_id: 9, revision: "preview" }
    })
  )
})
it("refuses a different preview after an audience change", async () => {
  const { open, writes } = setup(71, { stale: true })
  await open()
  expect(await screen.findByRole("alert")).toBeVisible()
  expect(screen.queryByText("Confirm and share")).toBeNull()
  expect(writes).toEqual([])
})
it("posts an update on the chosen explicit incident", async () => {
  const { open, writes } = setup(343, { explicit: true })
  await open()
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "Recovered" } })
  fireEvent.click(screen.getByText("Record event"))
  await waitFor(() =>
    expect(writes).toContainEqual({
      url: "/api/v1/app/incidents/INC-8/timeline",
      body: { operation: "event", body: "Recovered", response_revision: "response" }
    })
  )
})
it("requires a preview before attaching evidence", async () => {
  const { open, writes } = setup(346)
  await open()
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "Canary metrics" } })
  fireEvent.click(screen.getByText("Preview evidence"))
  const confirm = await screen.findByRole("button", { name: "Attach evidence" })
  expect(writes).toEqual([])
  fireEvent.click(confirm)
  await waitFor(() =>
    expect(writes).toContainEqual({
      url: "/api/v1/app/incident_decisions/attach",
      body: expect.objectContaining({ incident_id: "INC-8", evidence: "Canary metrics", revision: "proof" })
    })
  )
})

it("requests a decision on the draft without accepting it", async () => {
  const { open, writes } = setup(354)
  await open()
  const verification = await screen.findByLabelText("Verification")
  const dialog = screen.getByRole("dialog")
  expect(dialog).toContainElement(verification)
  expect(dialog).toHaveTextContent("INC-8 · Slow builds")
  for (const [label, value] of Object.entries({
    "Impact ended": "2026-01-02T10:00",
    Verification: "Canary passed",
    "Remaining risks": "None",
    Rationale: "Restored",
    Evidence: "Probe results"
  })) {
    fireEvent.change(await screen.findByLabelText(label), { target: { value } })
  }
  fireEvent.click(screen.getByRole("button", { name: "Request confirmation" }))
  await waitFor(() =>
    expect(writes).toContainEqual({
      url: "/api/v1/app/incidents/INC-8/response",
      body: expect.objectContaining({
        operation: "resolve",
        revision: "response",
        evidence: "Probe results",
        proposal: expect.objectContaining({ verification: "Canary passed", risks: "None" })
      })
    })
  )
  expect(writes.some((write) => write.url.endsWith("/decide"))).toBe(false)
})

it("submits the displayed draft for signature and leaves its decision to a reviewer", async () => {
  const { open, writes } = setup(350)
  await open()
  fireEvent.click(await screen.findByRole("button", { name: "Request sign-off for draft #12" }))
  await waitFor(() =>
    expect(writes).toContainEqual({
      url: "/api/v1/app/incidents/INC-8/review/request",
      body: { payload: expect.objectContaining({ review_revision: 12, revision: "review", evidence: version.evidence }) }
    })
  )
  expect(writes.some((write) => write.url.endsWith("/decide"))).toBe(false)
})

it("drops confirmation when a different group is selected", async () => {
  const { open, writes } = setup(339)
  await open()
  const select = await screen.findByRole("combobox", { name: "Group chat" })
  fireEvent.change(select, { target: { value: "group_id:7" } })
  const submit = screen.getByRole("button", { name: "Link a group" })
  expect(submit).toBeDisabled()
  fireEvent.click(screen.getByRole("checkbox"))
  fireEvent.change(select, { target: { value: "" } })
  fireEvent.change(select, { target: { value: "group_id:7" } })
  expect(submit).toBeDisabled()
  fireEvent.click(screen.getByRole("checkbox"))
  fireEvent.click(submit)
  await waitFor(() => expect(writes).toContainEqual({ url: "/api/v1/app/incidents/INC-8/chat", body: expect.objectContaining({ group_id: 7 }) }))
})

it("discovers the selected chat excerpt through the installed provider and removes the preview on disablement", async () => {
  const client = new QueryClient()
  const payload = { chat: { id: 41, current_user_id: 1 } } as ChatPayload
  let actions: ActionClient
  function Consumer() {
    const context = useActionContext()!
    useEffect(() => {
      actions = new ActionClient(context)
      return () => actions.dispose()
    }, [context])
    return <LinkedIncidents payload={payload} />
  }
  function view(enabled: boolean) {
    return (
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <ActionScope
            bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: enabled ? ["incidents"] : [] } }}
          >
            <Consumer />
          </ActionScope>
        </MemoryRouter>
      </QueryClientProvider>
    )
  }
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    if (url.endsWith("/incident_chats/41")) return jsonResponse({ incidents: [{ ...incident, web_path: "/incidents/INC-8" }] })
    if (url.endsWith("/messages")) return jsonResponse({ messages: [{ id: 47, excerpt: "Selected report", images: [] }] })
    if (url.endsWith("/preview"))
      return jsonResponse({ destination: current.id, revision: "reviewed", body: "Excerpt with source", readers: 2, outside_chat: 1 })
    if (url.endsWith("/discover")) {
      const { provider, focus } = JSON.parse(String(init?.body))
      return jsonResponse({
        failed: false,
        rows: provider === "incidents.response" && focus?.id === "INC-8:47" && focus.revision === "reviewed" ? [{ key: "message" }] : []
      })
    }
    return jsonResponse({}, 404)
  })
  const page = render(view(true))
  const search = () => actions.search("Promote to incident evidence", new AbortController().signal)
  fireEvent.click(await screen.findByText("Select evidence"))
  expect(await search()).toEqual([])
  fireEvent.click(await screen.findByText(/#47 · Preview evidence/))
  expect(await screen.findByText("Excerpt with source")).toBeVisible()
  const row = (await search()).find((item) => item.id === "incidents.response.message")!
  expect(row.inventory).toEqual([71])
  const prepared = actions!.prepare(row)!
  page.rerender(view(false))
  expect(screen.queryByText("Excerpt with source")).toBeNull()
  expect(await prepared.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
  page.rerender(view(true))
  expect(await screen.findByText("Select evidence")).toBeVisible()
  expect(await search()).toEqual([])
})

it("explains how to connect when there are no groups or other readers", async () => {
  const { open } = setup(339, { noGroups: true })
  await open()
  expect(await screen.findByText(/create or join a group chat/i)).toBeVisible()
  expect(screen.queryByRole("combobox")).toBeNull()
})

it("binds an upload to the reader preview for the selected incident", async () => {
  const { open, writes } = setup(341)
  await open()
  fireEvent.change(await screen.findByLabelText("Caption"), { target: { value: "Trace" } })
  fireEvent.change(screen.getByLabelText(/Paste, drop or choose/), { target: { files: [new File(["data"], "trace.txt", { type: "text/plain" })] } })
  fireEvent.click(screen.getByRole("button", { name: "Attach file" }))
  await waitFor(() =>
    expect(writes).toContainEqual({ url: "/api/v1/app/incidents/INC-8/media", body: expect.objectContaining({ response_revision: "response", body: "Trace" }) })
  )
})
