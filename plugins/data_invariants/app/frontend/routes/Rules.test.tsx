import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import Rules from "./Rules"

afterEach(() => vi.restoreAllMocks())

it("shows suspended recovery and requires an explicit rewind checkpoint before activation", async () => {
  const rule = {
    id: 4,
    name: "Owners",
    state: "invalid",
    actions: ["activate", "test", "cursor"],
    recovery: "Restore the credential.",
    active_version_id: 7,
    versions: [
      { id: 7, number: 1, incremental: true },
      { id: 8, number: 2, incremental: true }
    ]
  }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse(String(url).endsWith("invariants") ? { rules: true } : { rule }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/rules/4"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText(rule.recovery)).toBeInTheDocument()
  expect(screen.getByText("Observation suspended")).toBeInTheDocument()
  expect(screen.queryByLabelText("Filing mode")).toBeNull()
  const button = screen.getByRole("button", { name: "Test and activate" })
  expect(button).toBeDisabled()
  fireEvent.change(screen.getByRole("combobox", { name: /Cursor/ }), { target: { value: "rewind" } })
  expect(button).toBeDisabled()
  fireEvent.change(screen.getByRole("spinbutton"), { target: { value: "12" } })
  fireEvent.click(button)
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/data_invariants/rules/4/activate",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ version_id: 8, operation: "rewind", from_check_id: "12" }) })
    )
  )
})

it("shows bounded plan warnings and withholds publishing for a test-only user", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/test"))
      return jsonResponse({
        status: "ok",
        rows: 2,
        bytes: 32,
        duration_ms: 8,
        explain: { full_scans: 1, index_scans: 0 },
        warnings: ["review_full_scan_filters", "check_indexes_on_filter_and_order_columns"]
      })
    return jsonResponse(
      String(url).endsWith("invariants") ? { targets: true } : { target: { id: 3, name: "Reports", adapter: "postgresql", actions: ["test"] } }
    )
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets/3"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByLabelText("Read-only SQL query"), { target: { value: "SELECT id FROM owners" } })
  fireEvent.click(screen.getByRole("button", { name: "Test query" }))
  expect(await screen.findByText(/Full scan detected/)).toBeVisible()
  expect(screen.getByText(/Check indexes/)).toBeVisible()
  expect(screen.queryByText("Test and save version")).toBeNull()
  expect(screen.queryByText("Manage connection")).toBeNull()
})

it("shows incomplete check metadata without linking to an unauthorized rule", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) =>
    jsonResponse(
      String(url).endsWith("invariants")
        ? { checks: true }
        : {
            check: {
              id: 9,
              version: 3,
              cursor: { lower_set: true, upper_set: false },
              outcome: "unknown",
              state: "failed",
              deferrals: 2,
              truncated: true,
              failure: { code: "limit_exceeded" }
            }
          }
    )
  )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/checks/9"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("Unknown")).toBeVisible()
  expect(screen.getByText("limit_exceeded")).toBeVisible()
  expect(screen.getByText(/Set \(hidden\)/)).toBeVisible()
  expect(screen.queryByRole("link", { name: /Version/ })).toBeNull()
})

it("stages a full definition against the immutable version that was opened", async () => {
  const draft = {
    sql: "SELECT id FROM owners WHERE id > ?",
    parameters: [{ name: "minimum", type: "integer", value: "9007199254740993" }],
    identity_columns: ["id"],
    cursor: { strategy: "append_only", columns: ["id"], overlap: "9007199254740993", reconcile_interval_seconds: "9223372036854775807" },
    settings: { max_rows: 50 }
  }
  const version = { id: 5, number: 3, editable: true, draft }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/versions")) return jsonResponse({ status: "stale_version" })
    return jsonResponse(String(url).endsWith("invariants") ? { rules: true } : { version })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/rules/4/versions/5"]}>
        <Routes>
          <Route path="/data_invariants/rules/:rule_id/versions/:version_id" element={<Rules />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByLabelText("Read-only SQL query")).toHaveValue(draft.sql)
  expect(screen.getByLabelText(/Parameters, consistency/)).toHaveValue(JSON.stringify({ parameters: draft.parameters, settings: draft.settings }, null, 2))
  const pagination = { columns: ["id"], page_size: 25 }
  expect(screen.getByLabelText(/Incremental cursor/)).toHaveValue(JSON.stringify(draft.cursor, null, 2))
  fireEvent.change(screen.getByLabelText(/Keyset pagination/), { target: { value: JSON.stringify(pagination) } })
  fireEvent.click(screen.getByRole("button", { name: "Test and save version" }))
  expect(await screen.findByText(/stale_version/)).toBeVisible()
  const request = fetch.mock.calls.find(([url]) => String(url) === "/api/v1/app/data_invariants/rules/4/versions")
  expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ expected_number: 3, draft: { ...draft, pagination } })
})

it("prevents rounding new integer binds and keeps the saved version's plan warnings on the rule page", async () => {
  const rule = { id: 4, name: "Large owners", state: "draft", actions: [], versions: [{ id: 8, number: 1 }] }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/targets/3/rules"))
      return jsonResponse({
        rule_id: 4,
        version_id: 8,
        test: { status: "ok", explain: { full_scans: 1, index_scans: 0 }, warnings: ["review_full_scan_filters", "check_indexes_on_filter_and_order_columns"] }
      })
    if (String(url).endsWith("/rules/4")) return jsonResponse({ rule })
    return jsonResponse(
      String(url).endsWith("invariants") ? { targets: true } : { target: { id: 3, name: "Reports", adapter: "postgresql", actions: ["test", "edit"] } }
    )
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets/3"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByLabelText("Read-only SQL query"), { target: { value: "SELECT id FROM owners WHERE id > ?" } })
  fireEvent.change(screen.getByLabelText("Name"), { target: { value: rule.name } })
  const options = screen.getByLabelText(/Parameters, consistency/)
  const raw = '{"parameters":[{"name":"minimum","type":"integer","value":9007199254740993}]}'
  fireEvent.change(options, { target: { value: raw } })
  fireEvent.click(screen.getByRole("button", { name: "Test query" }))
  expect(screen.getByText(/double quotes/)).toBeVisible()
  expect(fetch.mock.calls.some(([, init]) => init?.method === "POST")).toBe(false)
  fireEvent.change(options, { target: { value: raw.replace("9007199254740993", '"9007199254740993"') } })
  fireEvent.click(screen.getByRole("button", { name: "Test and save version" }))
  expect(await screen.findByText(rule.name)).toBeVisible()
  const request = fetch.mock.calls.find(([url]) => String(url).endsWith("/targets/3/rules"))
  expect(JSON.parse(String(request?.[1]?.body)).draft.parameters[0].value).toBe("9007199254740993")
  expect(screen.getByText(/1 full scans/)).toBeVisible()
  expect(screen.getByText(/Full scan detected/)).toBeVisible()
  expect(screen.getByText(/Check indexes/)).toBeVisible()
})

it("blocks unsafe cursor numbers before preview and sends quoted values exactly", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/test")) return jsonResponse({ status: "ok" })
    return jsonResponse(
      String(url).endsWith("invariants") ? { targets: true } : { target: { id: 3, name: "Reports", adapter: "postgresql", actions: ["test"] } }
    )
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets/3"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByLabelText("Read-only SQL query"), { target: { value: "SELECT id FROM owners" } })
  const input = screen.getByLabelText(/Incremental cursor/)
  const preview = screen.getByRole("button", { name: "Test query" })
  const cursor = { strategy: "append_only", columns: ["id"], overlap: "9007199254740993", reconcile_interval_seconds: "9223372036854775807" }
  for (const value of [cursor.overlap, cursor.reconcile_interval_seconds]) {
    fireEvent.change(input, { target: { value: JSON.stringify(cursor).replace(JSON.stringify(value), value) } })
    fireEvent.click(preview)
    expect(screen.getByText(/double quotes/)).toBeVisible()
    expect(fetch.mock.calls.some(([, init]) => init?.method === "POST")).toBe(false)
  }
  fireEvent.change(input, { target: { value: JSON.stringify(cursor) } })
  fireEvent.click(preview)
  expect(await screen.findByText(/Result · ok/)).toBeVisible()
  const request = fetch.mock.calls.find(([url]) => String(url).endsWith("/targets/3/test"))
  expect(JSON.parse(String(request?.[1]?.body)).draft.cursor).toEqual(cursor)
})

const episode = {
  id: 8,
  identity: 3,
  rule_id: 6,
  generation: 2,
  prior_claim: 3,
  first_detected_at: "2026-01-01T00:00:00Z",
  last_detected_at: "2026-01-03T00:00:00Z",
  detection_count: 2,
  evidence: { note: "[redacted]" }
}

function violationsPage(payload: object, path = "/8") {
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url, init) =>
      jsonResponse(String(url).endsWith("invariants") ? { violations: true } : init?.method === "POST" ? { state: "queued", check_id: 17 } : payload)
    )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/violations" + path]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  return fetch
}

it("opens violation-only links with masked history and no unauthorized actions", async () => {
  violationsPage({
    violation: {
      ...episode,
      suspended: true,
      disposition: "accepted_legacy",
      disposition_at: episode.last_detected_at,
      disposition_reason: "Imported records"
    },
    occurrences: [{ id: 2, detected_at: episode.last_detected_at, changed: true, evidence: episode.evidence }]
  })
  expect(await screen.findByText("Accepted legacy inconsistency")).toBeInTheDocument()
  expect(screen.getByText(/Imported records/)).toBeInTheDocument()
  expect(screen.getByText(/Observation suspended/)).toBeInTheDocument()
  expect(screen.getByText(/Recurred after/)).toHaveAttribute("href", "/data_invariants/violations/3")
  expect(screen.getByText("Masked evidence changed")).toBeInTheDocument()
  expect(screen.queryByRole("button")).not.toBeInTheDocument()
  expect(screen.queryByRole("combobox")).not.toBeInTheDocument()
})

it("requires a decision and reason without offering manual resolution or execution", async () => {
  const fetch = violationsPage({ violation: { ...episode, decide: true } })
  const save = await screen.findByRole("button", { name: "Record decision" })
  expect(screen.queryByRole("option", { name: "Resolved" })).not.toBeInTheDocument()
  expect(screen.queryByText("Recheck rule")).not.toBeInTheDocument()
  fireEvent.change(screen.getByRole("combobox"), { target: { value: "waived" } })
  expect(save).toBeDisabled()
  fireEvent.change(screen.getByRole("textbox"), { target: { value: "Reviewed import" } })
  fireEvent.click(save)
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/data_invariants/violations/8/disposition",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ decision: "waived", reason: "Reviewed import" }) })
    )
  )
})

it("links authorized resources and requests only the active version for recheck", async () => {
  const fetch = violationsPage({
    violation: {
      ...episode,
      can_view_rule: true,
      checks: true,
      recheck_version: 4,
      resolved_at: episode.last_detected_at,
      basis: "complete",
      resolution_check: 12
    },
    jobs: [{ job_id: 9, job_ref: "JOB-9", operator_instructions: { requested_outcome: "prevent_and_repair", version_number: 2 } }]
  })
  fireEvent.click(await screen.findByRole("button", { name: "Recheck rule" }))
  expect(await screen.findByText("#17")).toHaveAttribute("href", "/data_invariants/checks/17")
  expect(screen.getByText("#12")).toHaveAttribute("href", "/data_invariants/checks/12")
  expect(screen.getByText("JOB-9")).toHaveAttribute("href", "/jobs/9")
  expect(screen.getByText("Operator request for version 2 · Prevent and repair")).toBeInTheDocument()
  expect(screen.getByText("Rules #6")).toHaveAttribute("href", "/data_invariants/rules/6")
  expect(screen.queryByRole("combobox")).not.toBeInTheDocument()
  expect(fetch).toHaveBeenCalledWith(
    "/api/v1/app/data_invariants/violations/8/recheck",
    expect.objectContaining({ method: "POST", body: JSON.stringify({ version_id: 4 }) })
  )
})

it("renders the violations list with a shared status filter and episode links", async () => {
  violationsPage({ violations: [episode], filter: { and: [{ field: "status", op: "is", value: "open" }] } }, "")
  expect(await screen.findByRole("link", { name: "Episode #8" })).toHaveAttribute("href", "/data_invariants/violations/8")
  expect(screen.getByText("Status")).toBeInTheDocument()
})

it("wraps the reason search within the results column and keeps the remove button separate", async () => {
  violationsPage({ violations: [episode], filter: { and: [{ field: "search", op: "contains", value: "import" }] } }, "")
  const edit = await screen.findByRole("button", { name: /Identity.*import/ })
  const remove = screen.getByRole("button", { name: /Remove Identity.*filter/ })
  expect(edit).toHaveClass("min-w-0", "whitespace-normal", "break-words")
  expect(remove).toHaveClass("shrink-0")
  expect(edit.closest(".grid-cols-1")).toContainElement(screen.getByText("Detections · 2"))
})

it("saves explicit automatic Job instructions and limits from the rule editor", async () => {
  const rule = {
    id: 4,
    name: "Owners",
    state: "enabled",
    versions: [],
    actions: ["manage_job_policy"],
    job_policy: "disabled",
    policy_editor: { repositories: [{ id: 6, slug: "acme/orders" }], settings: {} }
  }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse(String(url).endsWith("invariants") ? { rules: true } : { rule }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/rules/4"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  const mode = await screen.findByLabelText("Filing mode")
  expect(mode).toHaveValue("disabled")
  fireEvent.change(mode, { target: { value: "manual" } })
  expect(screen.queryByLabelText("Required detections")).toBeNull()
  fireEvent.change(mode, { target: { value: "automatic" } })
  const settings = {
    repository_id: 6,
    requested_outcome: "investigate",
    grouping_key: "rule",
    max_violations: 3,
    max_evidence_bytes: 512,
    confirmations: 2,
    minimum_age_seconds: 300,
    cooldown_seconds: 600,
    max_active_jobs: 1,
    prompt_template: "Check {{rule}}"
  }
  const form = mode.closest("form")!
  expect(form.checkValidity()).toBe(false)
  for (const [key, value] of Object.entries(settings)) {
    fireEvent.change(form.elements.namedItem(key) as HTMLElement, { target: { value } })
  }
  fireEvent.click(screen.getByRole("button", { name: "Save Job policy" }))
  await waitFor(() => {
    const request = fetch.mock.calls.find(([url]) => String(url).endsWith("/rules/4/job_policy"))
    expect(JSON.parse(String(request?.[1]?.body))).toEqual({ mode: "automatic", settings })
  })
})

it("confirms the destination and outcome before filing and shows separate observations", async () => {
  const rule = { id: 4, name: "Owners", state: "enabled", actions: [], versions: [], violations: true }
  const filing = {
    rule_id: 4,
    repository: "acme/widgets",
    requested_outcome: "prevent_future_instances",
    violation_id: 13,
    rendered_prompt: "Prevent new violations only.",
    confirmation: "reviewed"
  }
  const jobs = [{ id: 2, job_id: 5, job_ref: "JOB-5", violation_id: 8, observations: { completed_at: "2026-01-01", recurrence_observed_at: "2026-01-02" } }]
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/file_job")) return jsonResponse({ status: "filed" })
    return jsonResponse(String(url).endsWith("invariants") ? { rules: true } : { rule, filing, jobs })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/rules/4"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: "File Job" }))
  expect(screen.getByText(filing.rendered_prompt)).toBeVisible()
  expect(screen.getByText(/acme\/widgets.*Prevent future instances/)).toBeVisible()
  expect(screen.getByText(/No check has confirmed/)).toBeVisible()
  expect(screen.getByText(/New episode observed/)).toBeVisible()
  expect(screen.getByText("Violation #8")).toHaveAttribute("href", "/data_invariants/violations/8")
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/file_job"))).toBe(false)
  fireEvent.click(screen.getByRole("button", { name: "Confirm filing" }))
  expect(await screen.findByText("Job linked.")).toBeVisible()
  expect(fetch).toHaveBeenCalledWith(
    "/api/v1/app/data_invariants/rules/4/file_job",
    expect.objectContaining({ method: "POST", body: JSON.stringify({ violation_id: 13, confirm: true, confirmation: "reviewed" }) })
  )
})

const connections = [{ id: 45, engine: "postgresql", label: "Sales", database: "orders", schema: "public" }]

it("registers a configured local target without sending an external credential", async () => {
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url) =>
      jsonResponse(String(url).endsWith("invariants") ? { targets: true, create_target: true, local_target: true } : { targets: [], connections })
    )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByLabelText("Name"), { target: { value: "Primary" } })
  fireEvent.change(screen.getByLabelText("Saved connection ID"), { target: { value: "45" } })
  fireEvent.change(screen.getByLabelText("Database engine"), { target: { value: "syrus" } })
  expect(screen.queryByLabelText("Saved connection ID")).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Save target" }))
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/data_invariants/targets",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ name: "Primary", adapter: "syrus" }) })
    )
  )
})

it("registers an external target by saved connection ID", async () => {
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url) => jsonResponse(String(url).endsWith("invariants") ? { targets: true, create_target: true } : { targets: [], connections }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByLabelText("Name"), { target: { value: "Reports" } })
  fireEvent.change(screen.getByLabelText("Saved connection ID"), { target: { value: "45" } })
  fireEvent.click(screen.getByRole("button", { name: "Save target" }))
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/data_invariants/targets",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ name: "Reports", adapter: "postgresql", connection_id: "45" }) })
    )
  )
})

it("shows the bound profile separately and omits the blank replacement ID when renaming", async () => {
  const target = { id: 3, name: "Reports", adapter: "postgresql", connection_id: 45, connections, actions: ["connections"], in_use: false }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse(String(url).endsWith("invariants") ? { targets: true } : { target }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets/3"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("Current connection ID · 45")).toBeVisible()
  expect(screen.getByLabelText("Saved connection ID")).toHaveAccessibleDescription("Leave this field blank to keep the current connection unchanged.")
  fireEvent.change(screen.getByLabelText("Name"), { target: { value: "Renamed" } })
  fireEvent.click(screen.getByRole("button", { name: "Save target" }))
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/data_invariants/targets/3",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ name: "Renamed", adapter: "postgresql" }) })
    )
  )
})

it.each(["mysql", "postgresql"])("gives safe guidance for inaccessible %s connection IDs", async (adapter) => {
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (init?.method === "POST") return jsonResponse({ error: { code: "not_found", message: "private diagnostic" } }, 404)
    return jsonResponse(
      String(url).endsWith("invariants") ? { targets: true, create_target: true } : { targets: [], connections: [{ ...connections[0], engine: adapter }] }
    )
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByLabelText("Name"), { target: { value: "Reports" } })
  fireEvent.change(screen.getByLabelText("Database engine"), { target: { value: adapter } })
  const input = screen.getByLabelText("Saved connection ID")
  expect(input).toHaveAccessibleDescription("Choose a connection authorized for Data Invariants.")
  fireEvent.change(input, { target: { value: "45" } })
  fireEvent.click(screen.getByRole("button", { name: "Save target" }))
  expect(await screen.findByText(/Check the saved connection ID, database engine and your permissions/)).toBeVisible()
  expect(screen.queryByText(/private diagnostic/)).toBeNull()
  expect(input).toHaveValue("45")
})

it("shows an empty disabled picker and offers management only when the server supplies the link", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) =>
    jsonResponse(String(url).endsWith("invariants") ? { targets: true, create_target: true } : { targets: [], connections: [], management_path: "/db_browser" })
  )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByLabelText("Saved connection ID")).toBeDisabled()
  expect(screen.getByText(/No authorized connections/)).toBeVisible()
  expect(screen.getByRole("link", { name: /Manage connections/ })).toHaveAttribute("href", "/db_browser")
  expect(screen.getByRole("button", { name: "Save target" })).toBeDisabled()
})

it("allows scoped replacement in the version editor without browser management and requires explicit reset", async () => {
  const target = {
    id: 3,
    name: "Reports",
    adapter: "postgresql",
    actions: ["test", "edit", "connections", "activate", "cursor"],
    connections,
    reset_required: true
  }
  const version = { id: 2, number: 1, editable: true, target, draft: { sql: "SELECT id FROM orders", identity_columns: ["id"] } }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse(String(url).endsWith("invariants") ? { rules: true } : { version }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/rules/4/versions/2"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("No current connection is visible.")).toBeVisible()
  expect(screen.queryByRole("link", { name: /Manage connections/ })).toBeNull()
  expect(screen.getByRole("option", { name: "Sales · #45 · postgresql · orders · public" })).toBeInTheDocument()
  fireEvent.change(screen.getByLabelText("Saved connection ID"), { target: { value: "45" } })
  const save = screen.getByRole("button", { name: "Save target" })
  expect(save).toBeDisabled()
  const summary = screen.getByText("Sales · #45 · postgresql · orders · public", { selector: "p" })
  expect(summary).toBeVisible()
  expect(summary).toHaveClass("[overflow-wrap:anywhere]")
  expect(screen.getByLabelText("Saved connection ID")).toHaveAccessibleDescription("Sales · #45 · postgresql · orders · public")
  expect(screen.getByLabelText("Read-only SQL query")).toBeDisabled()
  expect(screen.getByText(/Republish each rule after a bounded test/)).toBeVisible()
  fireEvent.click(screen.getByRole("checkbox", { name: /Stop all rules/ }))
  fireEvent.click(save)
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/data_invariants/targets/3",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ name: "Reports", adapter: "postgresql", connection_id: "45", confirm_reset: true }) })
    )
  )
})

it("excludes the selected primary from replica choices and clears the replica when the primary changes", async () => {
  const target = {
    id: 3,
    name: "Reports",
    adapter: "postgresql",
    actions: ["connections"],
    replica: true,
    connections: [...connections, { ...connections[0], id: 46, label: "Archive" }]
  }
  vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse(String(url).endsWith("invariants") ? { targets: true } : { target }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/data_invariants/targets/3"]}>
        <Rules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  const primary = await screen.findByLabelText("Saved connection ID")
  fireEvent.change(primary, { target: { value: "45" } })
  const replica = screen.getByLabelText("Saved replica connection")
  expect(replica).not.toHaveTextContent("Sales")
  expect(replica).toHaveTextContent("Archive")
  const save = screen.getByRole("button", { name: "Save target" })
  expect(save).toBeDisabled()
  fireEvent.change(replica, { target: { value: "46" } })
  expect(save).toBeEnabled()
  expect(primary).toHaveAccessibleDescription("Sales · #45 · postgresql · orders · public")
  expect(replica).toHaveAccessibleDescription("Archive · #46 · postgresql · orders · public")
  fireEvent.change(primary, { target: { value: "46" } })
  expect(primary).toHaveAccessibleDescription("Archive · #46 · postgresql · orders · public")
  expect(screen.queryByText(/Sales · #45/, { selector: "p" })).toBeNull()
  expect(replica).toHaveAccessibleDescription("Leave this field blank to keep the current connection unchanged.")
  expect(replica).toHaveValue("")
  expect(replica).not.toHaveTextContent("Archive")
  expect(save).toBeDisabled()
})
