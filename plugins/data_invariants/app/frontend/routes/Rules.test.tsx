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
