import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import { Graphs } from "./Graphs"

afterEach(() => {
  vi.restoreAllMocks()
  resetApiClientStateForTests()
})

function visit(writable = true) {
  const graphs: unknown[] = []
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (_, init) => {
    if (init?.method === "POST") {
      const { payload } = JSON.parse(String(init.body))
      graphs.push({ ...payload, id: 1, author: "Rae", created_at: "2026-01-01T00:00:00Z", version: 1 })
      return jsonResponse({ id: 1 })
    }
    return jsonResponse({ graphs: [...graphs], audience: "current", writable })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <Graphs reference="INC-7" />
    </QueryClientProvider>
  )
  return fetch
}

async function openDialog() {
  fireEvent.click(await screen.findByRole("button", { name: "Add graph" }))
  return within(screen.getByRole("dialog"))
}

it("keeps sample data opt-in and local", async () => {
  const fetch = visit()
  const dialog = await openDialog()
  expect(dialog.queryByText("Sample data")).toBeNull()
  fireEvent.click(dialog.getByText("Use sample CSV"))
  expect(dialog.getByRole("img", { name: "Preview" })).toBeVisible()
  expect(dialog.getByText("Sample data")).toBeVisible()
  expect(dialog.getByRole("button", { name: "Add graph" })).toBeDisabled()
  fireEvent.click(dialog.getByText("Clear sample"))
  expect(dialog.queryByRole("img")).toBeNull()
  expect(fetch.mock.calls.some(([, opts]) => opts?.method === "POST")).toBe(false)
})

it("previews selected series and reloads the published graph with gaps, offsets and attribution", async () => {
  const fetch = visit()
  const dialog = await openDialog()
  const change = (label: string, value: string) => fireEvent.change(dialog.getByLabelText(label), { target: { value } })
  change(
    "Paste CSV or tab-separated values",
    'Other,when,"Read, p95",Write\n99,2026-01-01T02:00:00+02:00,"5",\n99,2026-01-01T00:00:00Z,,3\n99,2026-01-01T00:01:00Z,,9'
  )
  change("Time column", "1")
  fireEvent.click(dialog.getByLabelText("Include Other"))
  change("Series name for Read, p95", "Latency")
  change("Plot", "step")
  change("Title", "Request times")
  change("Caption (Markdown)", "**Peak**")
  change("Source", "Dashboard")
  expect(dialog.getByText("Latency")).toBeVisible()
  fireEvent.click(dialog.getByRole("button", { name: "Add graph" }))
  const plot = await screen.findByRole("img", { name: "Request times" })
  expect(screen.getByText("Peak")).toBeVisible()
  expect(screen.getByText(/Rae · Dashboard/)).toBeVisible()
  expect(screen.getByText(/v1/)).toBeVisible()
  fireEvent.focus(plot)
  expect(screen.getByText("Latency · 5 ms")).toBeVisible()
  fireEvent.keyDown(plot, { key: "ArrowRight" })
  expect(screen.queryByText("Latency · 5 ms")).toBeNull()
  expect(screen.getByText("Write · 9 ms")).toBeVisible()
  const post = fetch.mock.calls.find(([, opts]) => opts?.method === "POST")
  const payload = JSON.parse(String(post?.[1]?.body)).payload
  expect(payload.plot).toBe("step")
  expect(payload.series[0].points).toEqual([
    [Date.UTC(2026, 0, 1), 5],
    [Date.UTC(2026, 0, 1, 0, 1), null]
  ])
  expect(JSON.stringify(payload)).not.toContain("Other")
})

it("loads a TSV file and blocks invalid replacements without leaving the old preview", async () => {
  visit()
  const dialog = await openDialog()
  const bytes = new TextEncoder().encode("timestamp\tCount\n2026-01-01T00:00:00Z\t2")
  fireEvent.change(dialog.getByLabelText("Upload CSV"), { target: { files: [{ size: bytes.length, arrayBuffer: async () => bytes.buffer }] } })
  expect(await dialog.findByRole("button", { name: "Count" })).toBeVisible()
  for (const [csv, problem] of [
    ["time,val\n2026-02-30T00:00:00Z,1", /ISO timestamp/],
    ["time,val\n2026-01-01T00:00:00Z,1\n2026-01-01T01:00:00+01:00,2", /Duplicate/],
    ["time,val\n2026-01-01T00:00:00Z,1\n2026-01-01T01:00:00Z,Infinity", /finite number/],
    ["time,a [s],b [ms]\n2026-01-01T00:00:00Z,1,2", /shared unit/],
    ["time,read_ms,write_s\n2026-01-01T00:00:00Z,1,2", /shared unit/],
    ['time,"bad\n2026-01-01T00:00:00Z,1', /quotation/],
    ["a".repeat(500001), /500 KB/]
  ] as const) {
    fireEvent.change(dialog.getByLabelText("Paste CSV or tab-separated values"), { target: { value: csv } })
    expect(dialog.getByRole("alert")).toHaveTextContent(problem)
    expect(dialog.queryByRole("img")).toBeNull()
    expect(dialog.getByRole("button", { name: "Add graph" })).toBeDisabled()
  }
})

it("does not offer publication to readers", async () => {
  visit(false)
  expect(await screen.findByText("No graphs yet.")).toBeVisible()
  expect(screen.queryByRole("button", { name: "Add graph" })).toBeNull()
})

it("keeps explicit mappings through a malformed edit and publishes only the corrected selection", async () => {
  const fetch = visit()
  const dialog = await openDialog()
  const change = (label: string, value: string) => fireEvent.change(dialog.getByLabelText(label), { target: { value } })
  const paste = (value: string) => change("Paste CSV or tab-separated values", "ID,when,Read\n123,2026-01-01T00:00:00Z," + value)
  paste("1")
  change("Time column", "1")
  fireEvent.click(dialog.getByLabelText("Include ID"))
  change("Series name for Read", "Latency")
  change("Unit", "s")
  change("Title", "Corrected")
  change("Caption (Markdown)", "Corrected measurements")
  paste('"')
  expect(dialog.getByRole("alert")).toBeVisible()
  paste("2")
  expect(dialog.getByLabelText("Include ID")).not.toBeChecked()
  fireEvent.click(dialog.getByRole("button", { name: "Add graph" }))
  await screen.findByRole("img", { name: "Corrected" })
  const post = fetch.mock.calls.find(([, opts]) => opts?.method === "POST")
  expect(JSON.parse(String(post?.[1]?.body)).payload.series).toEqual([{ name: "Latency", unit: "s", points: [[Date.UTC(2026, 0, 1), 2]] }])
})

it("rejects underflow and unsafe integers and accepts exact zero and safe boundaries", async () => {
  visit()
  const dialog = await openDialog()
  const paste = (v: string) =>
    fireEvent.change(dialog.getByLabelText("Paste CSV or tab-separated values"), {
      target: { value: "time,Count\n2026-01-01T00:00:00Z," + v }
    })
  for (const v of ["1e-400", "-1e-400", "9007199254740993", "-9007199254740992"]) {
    paste(v)
    expect(dialog.getByRole("alert")).toHaveTextContent(/Count.*2/)
    expect(dialog.queryByRole("img")).toBeNull()
  }
  for (const v of ["0e-400", "1e-300", "9007199254740991"]) {
    paste(v)
    expect(dialog.getByRole("img")).toBeVisible()
  }
  fireEvent.focus(dialog.getByRole("img"))
  expect(dialog.getByText("Count · 9,007,199,254,740,991 ms")).toBeVisible()
})

it("inspects the peak window across expansion and returns to the full time range", async () => {
  visit()
  const dialog = await openDialog()
  const change = (label: string, value: string) => fireEvent.change(dialog.getByLabelText(label), { target: { value } })
  change("Paste CSV or tab-separated values", "time,Read\n2026-01-01T00:00:00Z,1\n2026-01-01T00:10:00Z,7\n2026-01-01T00:20:00Z,2")
  change("Title", "Read peak")
  change("Caption (Markdown)", "Burst")
  fireEvent.click(dialog.getByRole("button", { name: "Add graph" }))
  await screen.findByRole("img", { name: "Read peak" })
  fireEvent.change(screen.getByLabelText("Time range"), { target: { value: "5" } })
  fireEvent.click(screen.getByRole("button", { name: "Expand graph" }))
  const expanded = within(screen.getByRole("dialog", { name: "Read peak" }))
  expect(expanded.getByLabelText("Time range")).toHaveValue("5")
  fireEvent.focus(expanded.getByRole("img"))
  expect(expanded.getByText("Read · 7 ms")).toBeVisible()
  fireEvent.click(expanded.getByRole("button", { name: "Close" }))
  fireEvent.change(screen.getByLabelText("Time range"), { target: { value: "0" } })
  fireEvent.focus(screen.getByRole("img"))
  expect(screen.getByText("Read · 1 ms")).toBeVisible()
})
