import { act, render, screen } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { reportFixture } from "@app/test/reportFixture"
import { jsonResponse } from "@app/testSupport"
import { ResultActions } from "../ResultActions"
import type { JobTestResultsPayload } from "../api/jobTests"

const run = {
  grader_name: "rspec",
  run_id: 5,
  id: 1,
  revision: "v1",
  head_sha: "abc",
  duration_ms: 500,
  passed_count: 3,
  failed_count: 1,
  total_count: 4,
  error_count: 0,
  skipped_count: 0
}
const data: JobTestResultsPayload = {
  comparison: [{ id: 22, name: "bad case", suite: "suite", previous: { status: "passed", duration_ms: 9 }, latest: { status: "failed", duration_ms: 10 } }],
  job_id: 12,
  workflow_id: 6,
  repository_id: 3,
  revision: "rev",
  can_file: true,
  test_runs: [run],
  baselines: [{ ...run, run_id: 3, id: 2, head_sha: "def", duration_ms: 300 }],
  suites: [
    {
      ...run,
      suite_name: "suite",
      visible_count: 1,
      test_cases: [
        {
          id: 22,
          test_run_id: 1,
          name: "bad case",
          status: "failed",
          suite_name: "suite",
          file_path: "spec/a.rb",
          duration_ms: 10,
          failure_message: null,
          failure_backtrace: null,
          output: null,
          flakiness_score: null,
          flakiness_failed_count: null,
          flakiness_total_count: null,
          flakiness_run_statuses: null
        }
      ]
    }
  ]
}
function Location() {
  const location = useLocation()
  return <output aria-label="location">{JSON.stringify([location.pathname, location.search, location.state])}</output>
}
function setup(payload = data) {
  const fixture = reportFixture("test_insights")
  const { Scope } = fixture
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  render(
    <MemoryRouter initialEntries={["/jobs/12?tab=tests&page=2"]}>
      <Scope>
        <ResultActions data={payload} />
        <Location />
      </Scope>
    </MemoryRouter>
  )
  return fixture
}
afterEach(() => vi.restoreAllMocks())
it.each([560, 710, 711])("inspects exact runs for %i", async (id) => {
  const { inventory, prepare } = setup()
  await inventory([560, 709, 710, 711, 714])
  await act(async () => {
    await (await prepare(id, id === 711 ? undefined : "def"))!.execute()
  })
  expect(screen.getByText(/rspec · #5 · abc/)).toBeVisible()
  if (id !== 711) {
    expect(screen.getByText("Δ 200 ms")).toBeVisible()
    expect(screen.getByText(/9 ms → .*10 ms/)).toBeVisible()
  }
})
it("filters failures without changing the revision or carrying a stale page", async () => {
  const { prepare } = setup()
  await act(async () => {
    await (await prepare(709, "Failed"))!.execute()
  })
  expect(screen.getByRole("status", { name: "location" })).toHaveTextContent("tab=tests&revision=rev&status=failed")
})
it("opens an editable Job draft for the exact failing case", async () => {
  const { prepare } = setup()
  await act(async () => {
    await (await prepare(714, "bad case"))!.execute()
  })
  const output = screen.getByRole("status", { name: "location" })
  expect(output).toHaveTextContent("/jobs/new")
  expect(output).toHaveTextContent("repository_id=3")
  expect(output).toHaveTextContent("spec/a.rb")
  expect(output).toHaveTextContent("abc")
})
it("withholds filing and blocks unmatched comparisons", async () => {
  const { inventory, prepare } = setup({ ...data, can_file: false, baselines: [] })
  await inventory([560, 709, 710, 711])
  expect(await prepare(710, "")).toBeUndefined()
})
it("does not open a draft after a result is replaced", async () => {
  const { prepare } = setup()
  vi.mocked(window.fetch).mockResolvedValue(jsonResponse({ ...data, revision: "changed" }))
  await expect((await prepare(714, "bad"))!.execute()).rejects.toThrow()
  expect(screen.getByRole("status", { name: "location" })).toHaveTextContent("/jobs/12")
})
