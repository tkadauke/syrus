import { expect, test, type Locator } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"
import { waitForPluginEnabled } from "../../../e2e/support/plugins"

test.beforeEach(async ({ page }) => {
  test.slow()
  await signInAsDemo(page)
  await page.goto("/admin/plugins")
  const card = page
    .getByRole("region", { name: "Registered plugins" })
    .locator("article")
    .filter({ has: page.getByRole("heading", { name: "Incidents", exact: true }) })
  await expect(card).toBeVisible()
  const enable = card.getByRole("button", { name: "Enable" })
  if (await enable.isVisible()) {
    await enable.click()
    await waitForPluginEnabled(page, "incidents")
  }
})

test("incident reports keep long affected areas and work links within phone and desktop widths", async ({ page }) => {
  const unknown = { seconds: null, unknown: 1 }
  const total = { incidents: 1, episodes: 1, recurrences: 0, detection: unknown, mitigation: unknown, recovery: unknown, impact: null }
  const name = "repository/" + "component".repeat(30)
  await page.route("**/api/v1/app/incidents?report=1", (route) =>
    route.fulfill({
      json: {
        group: "outstanding",
        counts: { outstanding: 1, approvals: 0 },
        filter: { and: [] },
        offset: 0,
        page_size: 25,
        rows: [{ display_id: "INC-7", title: name, state: "active", level: "L1", status: "pending", job_id: 13 }],
        impact: { total, areas: [{ ...total, name }], levels: [], months: [] }
      }
    })
  )
  await page.goto("/incidents?report=1")
  await page.getByText("Affected areas", { exact: true }).click()
  const area = page.getByRole("heading", { name })
  await expect(area).toBeVisible()
  await expect(page.getByRole("link", { name: "JOB-13", exact: true })).toBeVisible()
  for (const width of [360, 1280]) {
    await page.setViewportSize({ width, height: 800 })
    expect(
      await area.evaluate((node) => {
        const report = node.closest("section")!
        return report.scrollWidth <= report.clientWidth && report.getBoundingClientRect().right <= innerWidth
      })
    ).toBe(true)
  }
})

test("incident media fits a narrow phone and jumps to the original comment", async ({ page }) => {
  await page.setViewportSize({ width: 360, height: 800 })
  const file = { id: 5, filename: "trace".repeat(32) + ".log", byte_size: 200, content_type: "text/plain" }
  const item = { entry_id: 12, user_id: 4, recorded_at: "2026-01-01T12:00:00Z", actor_kind: "human" }
  const caption = "Error-" + "a".repeat(150)
  const incident = { display_id: "INC-7", title: "Outage", level: "L2", impact: "Slow requests\n".repeat(45), repositories: [] }
  await page.route("**/api/v1/app/incidents/INC-7**", (route) => {
    const path = new URL(route.request().url()).pathname
    if (path.endsWith("/media")) return route.fulfill({ json: { readers: 3, items: [{ ...item, ...file, caption }] } })
    if (path.endsWith("/timeline"))
      return route.fulfill({ json: { readers: 3, items: [{ ...item, media: file, body: caption, operation: "comment", occurred_at: item.recorded_at }] } })
    return route.fulfill({ json: { incident } })
  })
  await page.goto("/incidents/INC-7?media=1")
  const panel = page.locator("#timeline")
  await expect(panel.getByRole("link", { name: /Download/ })).toHaveCount(1)
  await panel.locator("input[type=file]").setInputFiles({ name: file.filename, mimeType: file.content_type, buffer: Buffer.from("trace") })
  await expect(panel.getByRole("button", { name: "Remove file" })).toBeVisible()
  expect(await panel.evaluate((node) => node.scrollWidth <= node.clientWidth && node.getBoundingClientRect().right <= innerWidth)).toBe(true)
  await panel.getByRole("link", { name: "View source entry" }).click()
  await expect(page).toHaveURL(/entry=12#timeline$/)
  await expect(panel.getByRole("button", { name: "Reply" })).toBeVisible()
  await expect(panel.getByText(caption)).toBeInViewport()

  await page.setViewportSize({ width: 1280, height: 720 })
  await page.goto("/incidents/INC-7?media=1")
  await panel.getByRole("link", { name: "View source entry" }).click()
  await expect(page).toHaveURL(/entry=12#timeline$/)
  await expect(panel.getByText(caption)).toBeInViewport()
})

test("dashboard duties bring the requested heading into view below the header", async ({ page }) => {
  const incident = { display_id: "INC-7", title: "Delayed builds", level: "L2", impact: "Slow requests\n".repeat(45), repositories: [] }
  const unknown = { seconds: null, unknown: 1 }
  const total = { incidents: 1, episodes: 1, recurrences: 0, detection: unknown, mitigation: unknown, recovery: unknown, impact: null }
  await page.route("**/api/v1/app/incidents?report=1**", (route) => {
    const group = new URL(route.request().url()).searchParams.get("group")
    return route.fulfill({
      json: {
        group,
        counts: { approvals: 1, reviews: 1 },
        filter: { and: [] },
        offset: 0,
        page_size: 25,
        rows: [{ ...incident, state: group === "reviews" ? "resolved" : "active", action: group === "approvals" ? "resolve" : undefined }],
        impact: { total, areas: [], levels: [], months: [] }
      }
    })
  })
  await page.route("**/api/v1/app/incidents/INC-7**", (route) =>
    route.fulfill({ json: { incident, items: [], versions: [], required: [], owners: [], follow_ups: [], responders: [], handovers: [] } })
  )
  await page.route("**/api/v1/app/incident_decisions?**", (route) =>
    route.fulfill({
      json: {
        decisions: [{ id: 8, action: "resolve", proposal: {}, requester: { user_id: 4, created_at: "2026-01-01T00:00:00Z" }, can_decide: true }]
      }
    })
  )
  for (const [width, group, heading] of [
    [360, "approvals", "Decisions"],
    [1280, "reviews", "Review"]
  ] as const) {
    await page.setViewportSize({ width, height: 720 })
    await page.goto("/incidents?report=1&group=" + group)
    await page.getByRole("link", { name: /Delayed builds/ }).click()
    const target = page.getByRole("heading", { name: heading, exact: true })
    await expect(target).toBeInViewport({ ratio: 1 })
    await expect
      .poll(() =>
        target.evaluate((node) => {
          const rect = node.getBoundingClientRect()
          return node.contains(document.elementFromPoint(rect.left + 1, rect.top + 1))
        })
      )
      .toBe(true)
  }
})

test("incident results immediately follow filters on desktop and phone", async ({ page }) => {
  const record = {
    display_id: "INC-7",
    level: "L2",
    title: "Delayed builds",
    web_path: "/incidents/INC-7",
    state: "active",
    repository_slugs: ["acme/" + "build".repeat(24)],
    lead_user_id: 8,
    last_activity_at: "2026-01-01T12:00:00Z"
  }
  await page.route("**/api/v1/app/incidents", (route) =>
    route.fulfill({
      json: {
        incidents: [record],
        filter: { and: [] },
        filter_schema: [{ field: "search", label: "Search", bucket: "string", operators: ["contains"], values: [] }],
        updates: [{ ...record, created_at: record.last_activity_at, outcome: null }]
      }
    })
  )
  for (const viewport of [
    { width: 1728, height: 917 },
    { width: 360, height: 800 }
  ]) {
    await page.setViewportSize(viewport)
    await page.goto("/incidents")
    const title = page.getByRole("link", { name: record.title, exact: true })
    await expect(title).toBeInViewport()
    const filter = page.getByRole("button", { name: "+ Add filter" })
    await expect(filter).toBeVisible()
    const gap = (await title.boundingBox())!.y - (await filter.boundingBox())!.y
    expect(gap).toBeGreaterThan(0)
    // Allow the control height, card padding and one line of level and state.
    expect(gap).toBeLessThan(125)
    const section = page.locator("section").filter({ has: title }).last()
    expect(await section.evaluate((node) => node.scrollWidth <= node.clientWidth && node.getBoundingClientRect().right <= innerWidth)).toBe(true)
    await section.getByText("Incident views").click()
    for (const name of ["Filing requests", "Recent updates", "Response duties and impact"]) {
      await expect(section.getByRole("link", { name })).toBeInViewport()
    }
    await section.getByRole("link", { name: "Recent updates" }).click()
    await expect(page.getByRole("heading", { name: "Recent updates" })).toBeVisible()
  }
})

test("incident activity scrolls independently on desktop and stacks behind a direct jump on phones", async ({ page }) => {
  const incident = { display_id: "INC-7", title: "Delayed builds", level: "L2", impact: "Slow requests\n".repeat(60), repositories: [] }
  const items = Array.from({ length: 25 }, (_, i) => ({
    operation: "event",
    entry_id: i + 1,
    user_id: 1,
    occurred_at: "2026-01-01T00:00:00Z",
    body: "Observation " + i
  }))
  await page.route("**/api/v1/app/incidents/INC-7**", (route) =>
    route.fulfill({
      json: {
        incident,
        readers: 2,
        items: route.request().url().includes("comments=1") ? [] : items
      }
    })
  )
  await page.route("**/api/v1/app/incident_decisions?**", (route) => route.fulfill({ json: { decisions: [] } }))
  for (const width of [1728, 1280, 390]) {
    await page.setViewportSize({ width, height: width === 1728 ? 917 : 800 })
    await page.goto("/incidents/INC-7")
    const panel = page.getByRole("complementary", { name: "Activity" })
    await expect(panel.getByRole("tab", { name: "Timeline", selected: true })).toBeVisible()
    const jump = page.getByRole("link", { name: "Activity", exact: true })
    if (width === 390) {
      await expect(panel).not.toBeInViewport()
      await jump.click()
      await expect(panel.getByRole("tab", { name: "Timeline" })).toBeInViewport()
    } else {
      await expect(jump).toBeHidden()
      const top = await panel.evaluate((node) => node.getBoundingClientRect().top)
      await panel.getByText("Observation 24", { exact: true }).scrollIntoViewIfNeeded()
      await expect(panel.getByText("Observation 0", { exact: true })).not.toBeInViewport()
      expect(await panel.evaluate((node) => node.getBoundingClientRect().top)).toBeCloseTo(top)
      await page.getByRole("tab", { name: "Team" }).click()
      const pane = page.getByTestId("app-scroll-pane")
      await pane.evaluate((node) => node.scrollTo(0, node.scrollHeight))
      await expect(page.getByRole("contentinfo")).toBeInViewport()
      await expect(panel.getByRole("tablist")).toBeInViewport({ ratio: 1 })
    }
    await panel.getByRole("tab", { name: "Comments" }).click()
    await expect(panel.getByText("No comments yet")).toBeVisible()
    expect(await panel.evaluate((node) => node.scrollWidth <= node.clientWidth && node.getBoundingClientRect().right <= innerWidth)).toBe(true)
  }
})

test("scientific tick labels and inspection tooltips fit saved, expanded and preview graphs", async ({ page }) => {
  const incident = { display_id: "INC-7", title: "Latency", level: "L2", impact: "Slow requests", repositories: [] }
  const values = [-0.00012345, 0.000082, 0.000012]
  const points = values.map((value, i) => [Date.UTC(2026, 0, 1, 0, i), value])
  const graph = {
    id: 1,
    title: "Delta",
    caption: "Changes",
    plot: "step",
    unit: "s",
    source: "Metrics",
    author: "Rae",
    created_at: "2026-01-01T00:02:00Z",
    version: 1,
    series: [{ name: "Change", unit: "s", points }]
  }
  await page.route("**/api/v1/app/incidents/INC-7**", (route) => {
    const path = new URL(route.request().url()).pathname
    if (path.endsWith("/graphs")) return route.fulfill({ json: { graphs: [graph], writable: true, audience: "current" } })
    if (path.endsWith("/timeline")) return route.fulfill({ json: { readers: 1, items: [] } })
    if (path.endsWith("/work")) return route.fulfill({ json: { links: [], incoming: [], relations: { job: [] } } })
    return route.fulfill({ json: { incident } })
  })
  await page.goto("/incidents/INC-7?work=1")
  const checkTicks = async (name: string) => {
    const card = page.getByRole("group", { name, exact: true })
    const labels = card.getByText(/^-\d.*E-/)
    await expect(labels.first()).toBeVisible()
    for (const width of [360, 1280]) {
      await page.setViewportSize({ width, height: 800 })
      const left = await card.evaluate((node) => node.getBoundingClientRect().left)
      for (const label of await labels.all()) {
        expect(await label.evaluate((node) => node.getBoundingClientRect().left)).toBeGreaterThan(left)
      }
    }
  }
  const checkTooltip = async (plot: Locator) => {
    await plot.hover()
    const stamp = plot.getByText("2026-01-01 00:01:00 UTC")
    await expect(stamp).toBeVisible()
    const bounds = await plot.evaluate((node) => node.getBoundingClientRect().toJSON())
    for (const text of [stamp, plot.getByText(/ · 0\.000082 /)]) {
      await expect(text).toBeVisible()
      const rect = await text.evaluate((node) => {
        const range = document.createRange()
        range.selectNodeContents(node)
        return range.getBoundingClientRect().toJSON()
      })
      expect(rect.left, "inspection text crosses the left edge").toBeGreaterThanOrEqual(bounds.left)
      expect(rect.right, "inspection text crosses the right edge").toBeLessThanOrEqual(bounds.right)
    }
  }
  await checkTicks("Delta")
  await page.setViewportSize({ width: 393, height: 852 })
  await checkTooltip(page.getByRole("img", { name: "Delta" }))
  await page.getByRole("button", { name: "Expand graph" }).click()
  await checkTooltip(page.getByRole("dialog").getByRole("img", { name: "Delta" }))
  await page.getByRole("button", { name: "Close", exact: true }).click()
  await page.getByRole("button", { name: "Add graph" }).click()
  await page.getByLabel("Paste CSV or tab-separated values").fill(["time,Change", ...points.map(([t, v]) => new Date(t).toISOString() + "," + v)].join("\n"))
  await checkTicks("Preview")
  await page.getByLabel("Series name for Change").fill("Measurement".repeat(6))
  const preview = page.getByRole("img", { name: "Preview" })
  await checkTooltip(preview)
  await page.setViewportSize({ width: 393, height: 852 })
  await checkTooltip(preview)
})

test("touch inspection and CSV download use the selected historical observations", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 })
  const incident = { display_id: "INC-7", title: "Latency", level: "L2", impact: "Slow requests", repositories: [] }
  const graph = {
    id: 3,
    version: 1,
    title: "Queue times",
    caption: "Recovery",
    source: "Metrics",
    author: "Rae",
    created_at: "2026-01-01T00:00:00Z",
    unit: "s",
    plot: "scatter",
    series: [
      {
        name: "=Queue",
        unit: "s",
        points: [
          [0, 1],
          [600000, 8],
          [1200000, 2]
        ]
      },
      { name: "Other", unit: "s", points: [[1000, 3]] }
    ],
    markers: [{ kind: "deployment", label: "Rollout", at: "1970-01-01T00:10:00Z" }]
  }
  await page.route("**/api/v1/app/incidents/INC-7**", (route) => {
    const url = new URL(route.request().url())
    if (url.pathname.endsWith("/graphs")) {
      if (url.searchParams.has("graph"))
        return route.fulfill({ json: { graph: url.searchParams.get("version") === "1" ? graph : { ...graph, version: 2 }, latest: 2, history: [] } })
      return route.fulfill({ json: { graphs: [] } })
    }
    if (url.pathname.endsWith("/work")) return route.fulfill({ json: { links: [], incoming: [], relations: { job: [] } } })
    if (url.pathname.endsWith("/timeline")) return route.fulfill({ json: { items: [], readers: 1 } })
    return route.fulfill({ json: { incident } })
  })
  await page.goto("/incidents/INC-7?work=1&graph=3&version=1")
  const plot = page.getByRole("img", { name: graph.title })
  await expect(plot).toBeVisible()
  await plot.scrollIntoViewIfNeeded()
  const box = await plot.boundingBox()
  await plot.dispatchEvent("pointerdown", { pointerType: "touch", clientX: box!.x + box!.width / 2 })
  await plot.dispatchEvent("pointerleave", { pointerType: "touch" })
  await expect(plot.getByText("=Queue · 8 s")).toBeVisible()
  await page.getByRole("button", { name: "Other" }).click()
  await page.getByLabel("Time range").selectOption("5")
  const download = page.waitForEvent("download")
  await page.getByRole("button", { name: "Download CSV" }).click()
  const file = await download
  expect(file.suggestedFilename()).toBe("graph-3-v1.csv")
  const stream = await file.createReadStream()
  let csv = ""
  for await (const chunk of stream) csv += chunk
  expect(csv).toContain(`"'=Queue","Other"`)
  expect(csv).toContain("1970-01-01T00:00:01.000Z,N/A,3")
  expect(csv).toContain("1970-01-01T00:20:00.000Z,2,N/A")
})

test("event and deployment captions stay separate and bar groups remain individually inspectable at both edges", async ({ page }) => {
  const incident = { display_id: "INC-7", title: "Storage", level: "L2", impact: "Slow", repositories: [] }
  const graph = {
    id: 1,
    title: "Storage latency",
    caption: "Delay",
    plot: "bar",
    unit: "ms",
    source: "Metrics",
    author: "Rae",
    created_at: "2026-01-01T00:01:00Z",
    version: 1,
    markers: [
      { kind: "event", label: "Storage queue saturation", at: "1970-01-01T00:00:38Z" },
      { kind: "deployment", label: "Production rollout", at: "1970-01-01T00:00:55Z" }
    ],
    series: ["Reads", "Writes"].map((name, i) => ({ name, unit: "ms", points: [0, 3000, 57000, 60000].map((t, j) => [t, 10 + j + i]) }))
  }
  await page.route("**/api/v1/app/incidents/INC-7**", (route) => {
    const path = new URL(route.request().url()).pathname
    if (path.endsWith("/graphs")) return route.fulfill({ json: { graphs: [graph] } })
    if (path.endsWith("/timeline")) return route.fulfill({ json: { readers: 1, items: [] } })
    if (path.endsWith("/work")) return route.fulfill({ json: { links: [], incoming: [], relations: { job: [] } } })
    return route.fulfill({ json: { incident } })
  })
  await page.goto("/incidents/INC-7?work=1")
  const plot = page.getByRole("img", { name: graph.title })
  await expect(plot).toBeVisible()
  for (const width of [1280, 393]) {
    await page.setViewportSize({ width, height: 852 })
    const event = plot.getByText(/Storage queue saturation/)
    const deployment = plot.getByText(/Production rollout/)
    await expect(event).toBeVisible()
    await expect(deployment).toBeVisible()
    expect(await event.evaluate((node) => node.getBoundingClientRect().right)).toBeLessThan(
      await deployment.evaluate((node) => node.getBoundingClientRect().left)
    )

    // Sample the painted bars above the baseline, in screen coordinates, to
    // verify that each pair is separate and its tooltip matches its timestamp.
    const bars = await plot.evaluate((node) => {
      const paths = Array.from(node.querySelectorAll<SVGPathElement>("g[aria-label] path"))
      const rect = node.getBoundingClientRect()
      const spans: { start: number; end: number }[] = []
      let previous = -1
      for (let x = 0; x < rect.width; x++) {
        const point = new DOMPoint(rect.left + x, rect.top + 0.75 * rect.height)
        const hits = paths.filter((path) => path.isPointInFill(point.matrixTransform(path.getScreenCTM()!.inverse())))
        if (hits.length > 1) throw new Error("Bars from different timestamps overlap")
        const index = paths.indexOf(hits[0])
        if (index >= 0 && previous !== index) spans.push({ start: x, end: x })
        if (index >= 0) spans[spans.length - 1].end = x
        previous = index
      }
      return spans
    })
    expect(bars).toHaveLength(graph.series.length * graph.series[0].points.length)
    for (const [i, bar] of bars.entries()) {
      await plot.hover({ position: { x: (bar.start + bar.end) / 2, y: 100 } })
      await expect(plot.getByText(`Reads · ${10 + Math.floor(i / 2)} ms`)).toBeVisible()
    }
  }
})
