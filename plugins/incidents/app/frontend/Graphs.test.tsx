import { MemoryRouter } from "react-router-dom"
import updateCard from "./tool_cards/update_incident_graph"
import publishCard from "./tool_cards/publish_incident_graph"
import readCard from "./tool_cards/read_incident_graphs"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import { Graphs } from "./Graphs"
import { GraphPlot } from "./GraphPlot"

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
  expect(screen.getByRole("button", { name: /v1/ })).toBeVisible()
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

function historyFixture(conflict = false, revoked = false) {
  const graph = {
    id: 42,
    title: "Latency",
    caption: "After recovery",
    source: "Metrics",
    plot: "line",
    unit: "ms",
    version: 4,
    author: "Rae",
    created_at: "2026-01-01T00:00:00Z",
    series: [{ name: "Read", unit: "ms", points: [[1000, 5]] }]
  }
  const history = [4, 3, 2, 1].map((version) => ({ ...graph, version, change_summary: "Snapshot " + version, series_count: 1, point_count: 1 }))
  const requests: Record<string, unknown>[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (init?.method === "POST") {
      requests.push(JSON.parse(String(init.body)).payload)
      if (conflict) return jsonResponse({ error: "conflict" }, 409)
      graph.version++
      graph.caption = "Restored"
      return jsonResponse(graph)
    }
    if (revoked && requests.length && String(url).includes("?graph=")) return jsonResponse({}, 404)
    const selected = String(url).includes("version=2") ? { ...graph, version: 2, caption: "At peak" } : graph
    return jsonResponse({
      graph: selected,
      latest: graph.version,
      history,
      graphs: conflict && requests.length ? [{ ...graph, id: 43, title: "New graph" }] : [graph],
      audience: "current",
      writable: true
    })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <Graphs reference="INC-7" />
    </QueryClientProvider>
  )
  return requests
}

it("inspects a pinned snapshot and confirms a new version against the current head", async () => {
  const requests = historyFixture()
  fireEvent.click(await screen.findByRole("button", { name: /v4/ }))
  fireEvent.click(await screen.findByRole("button", { name: "View v2" }))
  expect(await screen.findByText("At peak")).toBeVisible()
  expect(screen.getByRole("link", { name: "graph:42:v2" })).toHaveAttribute("href", "?work=1&source=1&graph=42&version=2#graph")
  expect(screen.queryByRole("button", { name: "Edit" })).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Back to latest" }))
  fireEvent.click(await screen.findByRole("button", { name: /v4/ }))
  fireEvent.click(await screen.findByRole("button", { name: "View v2" }))
  fireEvent.click(await screen.findByRole("button", { name: "Restore v2" }))
  expect(requests).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Restore as new version" }))
  expect(await screen.findByText("Restored")).toBeVisible()
  expect(requests).toEqual([expect.objectContaining({ id: 42, expected_version: 4, restore_version: 2, idempotency_key: expect.any(String) })])
})

it("keeps the pending title and independent CSV timestamps when a conflict pushes the graph off the loaded page", async () => {
  const requests = historyFixture(true)
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
  fireEvent.change(screen.getByLabelText("Title"), { target: { value: "Pending" } })
  fireEvent.click(screen.getByRole("button", { name: "Add series from CSV" }))
  const csv = "time,Write\n1970-01-01T00:00:02Z,7"
  fireEvent.change(screen.getByLabelText("Paste CSV or tab-separated values"), { target: { value: csv } })
  fireEvent.click(screen.getByRole("button", { name: "Save new version" }))
  await screen.findByText("New graph")
  expect(await screen.findByRole("alert")).toHaveTextContent(/draft is still here/)
  expect(screen.getByLabelText("Title")).toHaveValue("Pending")
  expect(screen.getByLabelText("Paste CSV or tab-separated values")).toHaveValue(csv)
  expect(requests[0]).toMatchObject({ expected_version: 4, series: [{ points: [[1000, 5]] }, { points: [[2000, 7]] }] })
})

it("closes a displaced draft when the graph itself is no longer accessible", async () => {
  historyFixture(true, true)
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
  fireEvent.change(screen.getByLabelText("Title"), { target: { value: "Private draft" } })
  fireEvent.click(screen.getByRole("button", { name: "Save v5" }))
  await screen.findByText("New graph")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(screen.queryByDisplayValue("Private draft")).toBeNull()
})

it.each([false, true])("resets inspection when the latest revision replaces hidden series (linked %s)", async (linked) => {
  const client = new QueryClient()
  let version = 1
  vi.spyOn(window, "fetch").mockImplementation(async () => {
    const graph = {
      id: 42,
      title: "Latency",
      source: "Dashboard",
      caption: "Peak",
      plot: "line",
      unit: "ms",
      created_at: "2026-01-01T00:00:00Z",
      version,
      actor_kind: "agent",
      user_id: 5,
      series: (version === 1 ? ["Read", "Write"] : ["Read"]).map((name) => ({ name, unit: "ms", points: [[1000, 5]] }))
    }
    return jsonResponse({ graph, latest: version, graphs: [graph] })
  })
  render(
    <QueryClientProvider client={client}>
      <Graphs reference="INC-7" target={linked ? { id: 42 } : undefined} />
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: "Read" }))
  fireEvent.change(screen.getByLabelText("Time range"), { target: { value: "5" } })
  fireEvent.click(screen.getByRole("button", { name: "Expand graph" }))
  version++
  await client.invalidateQueries()
  const expanded = within(screen.getByRole("dialog"))
  await expanded.findByRole("button", { name: /v2/ })
  fireEvent.click(expanded.getByRole("button", { name: "Close" }))
  expect(screen.getByRole("button", { name: "Read" })).toHaveAttribute("aria-pressed", "true")
  expect(screen.getByLabelText("Time range")).toHaveValue("0")
  expect(screen.getByText(/Chat agent · User #5/)).toBeVisible()
})

it("reports an unavailable graph for an inaccessible snapshot link", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) => (String(url).includes("?graph") ? jsonResponse({}, 404) : jsonResponse({ graphs: [] })))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <Graphs reference="INC-7" target={{ id: 42, version: 2 }} />
    </QueryClientProvider>
  )
  expect(await screen.findByRole("alert")).toHaveTextContent("Graph unavailable")
})

it("matches distinguishable line patterns to the legend even when theme colors coincide", async () => {
  visit()
  const dialog = await openDialog()
  fireEvent.change(dialog.getByLabelText("Paste CSV or tab-separated values"), {
    target: { value: "time,A,B,C,D,E,F\n2026-01-01T00:00:00Z,1,2,3,4,5,6\n2026-01-01T00:01:00Z,6,5,4,3,2,1" }
  })
  const patterns = ["A", "B", "C", "D", "E", "F"].map((name) => {
    const legend = dialog.getByRole("button", { name }).querySelector("path")
    const line = dialog.getByRole("img").querySelector(`g[aria-label="${name}"] path[fill="none"]`)
    expect(line).toBeInTheDocument()
    expect(legend).toBeInTheDocument()
    expect(line?.getAttribute("stroke-dasharray")).toBe(legend?.getAttribute("stroke-dasharray"))
    return line?.getAttribute("stroke-dasharray")
  })
  expect(new Set(patterns).size).toBe(patterns.length)
})

it("synchronizes absolute windows across different peaks without changing the evidence", async () => {
  const long = "Measurement".repeat(9)
  const graphs = ["Latency", "Throughput"].map((title, i) => ({
    id: i + 1,
    title,
    version: 1,
    unit: "ms",
    plot: i ? "bar" : "scatter",
    caption: "Observed",
    source: "Metrics",
    author: "Rae",
    created_at: "2026-01-01T00:00:00Z",
    series: [
      {
        name: long,
        unit: "ms",
        points: [
          [0, 1],
          [600000, i ? 2 : 9],
          [1200000, i ? 8 : 2]
        ]
      },
      { name: "Other", unit: "ms", points: [[50000, 3]] }
    ],
    milestones: [{ kind: "impact_ended_at", pending: true, at: "1970-01-01T01:10:00+01:00" }]
  }))
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ graphs }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <Graphs reference="INC-7" />
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByLabelText("Sync time ranges"))
  const first = within(screen.getByRole("group", { name: "Latency" }))
  const second = within(screen.getByRole("group", { name: "Throughput" }))
  fireEvent.click(first.getByRole("button", { name: "Other" }))
  expect(first.getByRole("button", { name: long })).toBeDisabled()
  fireEvent.change(first.getByLabelText("Time range"), { target: { value: "5" } })
  const plot = second.getByRole("img")
  fireEvent.focus(plot)
  expect(second.getByText(long + " · 2 ms")).toBeVisible()
  fireEvent.click(second.getByText(/Markers and intervals/))
  expect(second.getByText(/Awaiting a decision.*1970-01-01T00:10:00.000Z/)).toBeVisible()
  fireEvent.change(second.getByLabelText("Time range"), { target: { value: "0" } })
  fireEvent.keyDown(plot, { key: "End" })
  expect(second.getByText(long + " · 8 ms")).toBeVisible()
  fireEvent.keyDown(plot, { key: "Home" })
  expect(second.getByText(long + " · 1 ms")).toBeVisible()
  fireEvent.click(second.getByRole("button", { name: "Data table" }))
  expect(second.getByRole("table")).toHaveTextContent("1970-01-01 00:00:50")
  expect(fetch.mock.calls.some(([, init]) => init?.method === "POST")).toBe(false)
})

it("publishes a labeled deployment interval and overview preference with the chosen plot", async () => {
  const fetch = visit()
  const dialog = await openDialog()
  const change = (label: string, value: string) => fireEvent.change(dialog.getByLabelText(label), { target: { value } })
  change("Paste CSV or tab-separated values", "time,Read\n2026-01-01T00:00:00Z,3\n2026-01-01T00:20:00Z,5")
  change("Title", "Read")
  change("Caption (Markdown)", "Recovery")
  change("Plot", "bar")
  fireEvent.click(dialog.getByLabelText("Pin below Impact on the overview"))
  fireEvent.click(dialog.getByText("Markers and intervals"))
  fireEvent.click(dialog.getByText(/Add marker/))
  change("Marker type", "deployment")
  change("Label", "Deploy")
  const start = dialog.getByLabelText<HTMLInputElement>("Start (ISO with time zone)")
  const end = dialog.getByLabelText<HTMLInputElement>("End (optional, ISO with time zone)")
  expect(Date.parse(end.placeholder)).toBeGreaterThan(Date.parse(start.placeholder))
  change("Start (ISO with time zone)", "2026-01-01T01:01:00")
  expect(dialog.getByRole("button", { name: "Add graph" })).toBeDisabled()
  change("Start (ISO with time zone)", "2026-01-01T01:01:00+01:00")
  change("End (optional, ISO with time zone)", "2026-01-01T00:02:00Z")
  fireEvent.click(dialog.getByRole("button", { name: "Add graph" }))
  await screen.findByRole("img", { name: "Read" })
  const post = fetch.mock.calls.find(([, init]) => init?.method === "POST")
  expect(JSON.parse(String(post?.[1]?.body)).payload).toMatchObject({
    pinned: true,
    plot: "bar",
    markers: [{ kind: "deployment", label: "Deploy", at: "2026-01-01T00:01:00.000Z", end: "2026-01-01T00:02:00.000Z" }]
  })
})

const edgeSeries = [
  {
    name: "Reads",
    unit: "ms",
    points: [
      [0, 80],
      [3000, 20],
      [57000, 30],
      [60000, 90]
    ] as [number, number][]
  }
]

it("inspects the actual bar under the pointer near either end of an uneven range", () => {
  render(<GraphPlot label="Latency" plot="bar" series={edgeSeries} />)
  const chart = screen.getByRole("img", { name: "Latency" })
  vi.spyOn(chart, "getBoundingClientRect").mockReturnValue(new DOMRect(0, 0, 1000, 200))
  for (const [clientX, value] of [
    [28, 80],
    [54, 20],
    [946, 30],
    [972, 90]
  ]) {
    fireEvent(chart, new MouseEvent("pointermove", { bubbles: true, clientX }))
    expect(within(chart).getByText(`Reads · ${value} ms`)).toBeVisible()
  }
})

it.each(["bar", "scatter"] as const)("matches %s symbols to the legend independently of theme colors", (plot) => {
  const series = ["A", "B", "C", "D", "E", "F"].map((name) => ({ ...edgeSeries[0], name }))
  render(
    <div data-theme="terracotta">
      <GraphPlot label="Latency" plot={plot} series={series} />
    </div>
  )
  const chart = screen.getByRole("img", { name: "Latency" })
  const styles = series.map(({ name }) => {
    const key = screen.getByRole("button", { name }).querySelector("svg")!
    const group = chart.querySelector(`g[aria-label="${name}"]`)!
    if (plot === "bar") {
      const fill = group.querySelector("path")!.getAttribute("fill")
      expect(fill).toMatch(/^url\(#/)
      expect(key.querySelector("rect[fill^=url]")?.getAttribute("fill")).toBe(fill)
      const pattern = document.getElementById(fill!.slice(5, -1))!
      return pattern.querySelector("path")?.getAttribute("d")
    }
    const shape = key.querySelector("path")!.getAttribute("d")!
    expect(group.querySelector("path")!.getAttribute("d")).toContain(shape.slice(4))
    return shape
  })
  expect(new Set(styles).size).toBe(series.length)
})

it("continues labeling dense milestones after skipping nearby annotations", () => {
  const markers = Array.from({ length: 11 }, (_, i) => ({ kind: "detected_at" as const, at: new Date(i * 6000).toISOString(), pending: i % 2 === 1 }))
  render(<GraphPlot label="Latency" plot="step" series={edgeSeries} markers={markers} />)
  const chart = within(screen.getByRole("img", { name: "Latency" }))
  expect(chart.getAllByText(/Awaiting a decision/)[0]).toBeVisible()
  expect(chart.getAllByText(/00:00:[3-5]|00:01:00/).length).toBeGreaterThan(0)
})

it("keeps an editable request pinned to the inspected version until explicitly sent", async () => {
  const client = new QueryClient()
  const sent: unknown[] = []
  let version = 2
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (init?.method === "POST") {
      sent.push([String(url), JSON.parse(String(init.body))])
      return jsonResponse({ redirect_to: "/chats/1" })
    }
    const graph = {
      id: 42,
      version,
      title: "Latency",
      caption: "Spike",
      source: "Metrics",
      plot: "line",
      unit: "ms",
      author: "Rae",
      created_at: "2026-01-01T00:00:00Z",
      series: [{ name: "Read", unit: "ms", points: [[1000, 5]] }]
    }
    return jsonResponse({ graphs: [graph], graph, latest: version, audience: "current", writable: true })
  })
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <Graphs reference="INC-7" repositories={[{ id: 8, slug: "org/api" }]} />
      </QueryClientProvider>
    </MemoryRouter>
  )
  fireEvent.click(await screen.findByRole("button", { name: "Ask an agent" }))
  fireEvent.change(screen.getByLabelText("Request"), { target: { value: "Check recovery once" } })
  version++
  await client.invalidateQueries()
  expect(await screen.findByRole("link", { name: "graph:42:v3" })).toBeVisible()
  expect(screen.getByLabelText("Request")).toHaveValue("Check recovery once")
  expect(sent).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Send to new chat" }))
  await waitFor(() => expect(sent).toEqual([["/api/v1/app/chats", { repository_id: "8", chat_message: { text: "INC-7 · graph:42:v2\nCheck recovery once" } }]]))
})

it.each([updateCard, publishCard, readCard])("renders only freshly authorized graph links for $toolName", async (card) => {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ incident: "INC-7", links: [[42, 3]] }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      {card.renderExpanded({
        toolName: card.toolName,
        resultBody: "",
        chatSessionId: 4,
        parsedResult: { private_card: "opaque", title: "Private title" },
        resultError: false
      })}
    </QueryClientProvider>
  )
  expect(await screen.findByRole("link", { name: /graph:42:v3/ })).toHaveAttribute("href", "/incidents/INC-7?work=1&source=1&graph=42&version=3#graph")
  expect(screen.queryByText("Private title")).toBeNull()
})
