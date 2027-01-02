import { act, fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { reportFixture } from "@app/test/reportFixture"
import { jsonResponse } from "@app/testSupport"
import { SpendingTrend } from "../SpendingTrend"
import type { SpendingPayload } from "../api/spending"

const trend = Array.from({ length: 10 }, (_, i) => ({ date: "2026-12-" + (10 + i), total_usd: i }))
const payload = {
  trend,
  scope: { user_id: 1, admin: false },
  filters: { start_date: trend[0].date, end_date: trend[9].date },
  filter: { and: [{ field: "agent_provider", op: "is", value: "provider" }] },
  breakdowns: {
    repositories: [
      { id: 7, label: "repo" },
      { id: "other", label: "Other" }
    ]
  }
} as unknown as SpendingPayload
function Report() {
  const location = useLocation()
  return (
    <>
      <SpendingTrend
        key={location.search}
        payload={payload}
        pathname={location.pathname}
        search={location.search}
        Chart={({ points }) => <p>{points.length}</p>}
      />
      <output aria-label="location">{location.search}</output>
    </>
  )
}
function setup() {
  const fixture = reportFixture("spending_insights")
  const { Scope } = fixture
  const view = (enabled: boolean) => (
    <MemoryRouter initialEntries={["/insights/spending?zoom=7&ignored=secret"]}>
      <Scope enabled={enabled}>
        <Report />
      </Scope>
    </MemoryRouter>
  )
  const { rerender } = render(view(true))
  return { ...fixture, disable: () => rerender(view(false)) }
}
afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})
it("copies the chart scope, resets zoom, and blocks another reset", async () => {
  const writeText = vi.fn()
  vi.stubGlobal("navigator", { clipboard: { writeText } })
  const { inventory, prepare, search } = setup()
  await inventory([554, 555, 556, 557, 558, 559])
  await (await prepare(558))!.execute()
  const url = new URL(writeText.mock.calls[0][0])
  expect(url.hash).toBe("#daily-spending")
  expect(url.searchParams.get("zoom")).toBe("7")
  expect(url.searchParams.has("ignored")).toBe(false)
  await act(async () => {
    await (await prepare(559))!.execute()
  })
  expect(screen.getByText("10")).toBeVisible()
  expect((await search()).find((row) => row.key === "reset")?.disabled).toBeTruthy()
})
it.each([
  [554, "7 days", "created_at", ["2026-12-13", "2026-12-19"]],
  [556, "repo", "repository_id", 7]
] as const)("changes only the requested filter for %i", async (id, query, field, value) => {
  const { prepare } = setup()
  await act(async () => {
    await (await prepare(id, query))!.execute()
  })
  const q = new URLSearchParams(screen.getByRole("status", { name: "location" }).textContent!).get("q")!
  expect(JSON.parse(atob(q.replaceAll("-", "+").replaceAll("_", "/"))).and).toEqual([
    ...(payload.filter.and as unknown[]),
    { field, op: id === 554 ? "between" : "is", value }
  ])
})
it("compares the previous period to the seven visible days", async () => {
  const { prepare } = setup()
  vi.spyOn(window, "fetch").mockResolvedValue(
    jsonResponse({
      ...payload,
      filters: { start_date: "2026-12-06", end_date: "2026-12-12" },
      trend: [
        { date: "2026-12-06", total_usd: 1 },
        { date: "2026-12-12", total_usd: 4 }
      ]
    })
  )
  await act(async () => {
    await (await prepare(555, "previous"))!.execute()
  })
  expect(screen.getByText(/2026-12-06 – 2026-12-12/)).toBeVisible()
})
it("exports only the visible dates and amounts, without report metadata", async () => {
  const { prepare } = setup()
  let exported: Blob | undefined
  vi.spyOn(URL, "createObjectURL").mockImplementation((blob) => {
    exported = blob as Blob
    return "blob:report"
  })
  vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  await (await prepare(557, "json"))!.execute()
  const reader = new FileReader()
  const content = new Promise((resolve) => {
    reader.onload = () => resolve(reader.result)
  })
  reader.readAsText(exported!)
  expect(JSON.parse(String(await content))).toEqual(trend.slice(-7))
})

it.each([554, 555])("closes the custom dates form for %i when spending is disabled", async (id) => {
  const { prepare, disable } = setup()
  await act(async () => {
    await (await prepare(id, "Custom dates"))!.execute()
  })
  expect(screen.getByLabelText("From")).toBeVisible()
  disable()
  expect(screen.queryByLabelText("From")).toBeNull()
  expect(screen.queryByRole("button", { name: /Actions/ })).toBeNull()
})

it("aborts a pending custom comparison on disablement and ignores late data", async () => {
  const { prepare, disable } = setup()
  let finish!: (response: Response) => void
  const response = new Promise<Response>((resolve) => {
    finish = resolve
  })
  const request = vi.spyOn(window, "fetch").mockReturnValue(response)
  await act(async () => {
    await (await prepare(555, "Custom dates"))!.execute()
  })
  fireEvent.click(screen.getByRole("button", { name: "Compare periods" }))
  const signal = request.mock.calls[0][1]?.signal
  disable()
  expect(signal?.aborted).toBe(true)
  await act(async () => {
    finish(jsonResponse(payload))
  })
  expect(screen.queryByText(/2026-12-10 – 2026-12-19/)).toBeNull()
})
