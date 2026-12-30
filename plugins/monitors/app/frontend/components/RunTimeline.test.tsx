import { render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it } from "vitest"
import { historyPayload, historyRun } from "../monitorsFixtures"
import { RunTimeline } from "./RunTimeline"

function renderTimeline(runs = historyPayload().runs) {
  render(
    <MemoryRouter initialEntries={["/monitors/1"]}>
      <RunTimeline runs={runs} />
    </MemoryRouter>
  )
}

describe("RunTimeline", () => {
  it("marks each run as a pass, flake or failure, oldest on the left, each opening its inspector", () => {
    renderTimeline()

    const marks = within(screen.getByRole("list", { name: "Run timeline, oldest first" })).getAllByRole("link")
    expect(marks.map((mark) => mark.getAttribute("href"))).toEqual(
      historyPayload()
        .runs.reverse()
        .map((run) => `/monitors/runs/${run.id}`)
    )
    expect(marks.map((mark) => mark.getAttribute("aria-label"))).toEqual(["Run #50: Passed", "Run #51: Passed", "Run #52: Flaked", "Run #53: Failed"])
  })

  it("counts each kind in the legend and leaves out kinds with no runs", () => {
    renderTimeline()

    const legend = screen.getByRole("list", { name: "Timeline legend" })
    expect(within(legend).getByText("Passed: 2")).toBeInTheDocument()
    expect(within(legend).getByText("Flaked: 1")).toBeInTheDocument()
    expect(within(legend).getByText("Failed: 1")).toBeInTheDocument()
    expect(within(legend).queryByText(/Cancelled/)).toBeNull()
  })

  it("shows cancelled and interrupted runs as their own kinds, never as failures", () => {
    renderTimeline([historyRun({ id: 2, kind: "interrupted", state: "interrupted" }), historyRun({ id: 1, kind: "cancelled", state: "cancelled" })])

    const legend = screen.getByRole("list", { name: "Timeline legend" })
    expect(within(legend).getByText("Interrupted: 1")).toBeInTheDocument()
    expect(within(legend).getByText("Cancelled: 1")).toBeInTheDocument()
    expect(within(legend).queryByText(/Failed/)).toBeNull()
  })

  it("says so when there are no runs", () => {
    renderTimeline([])

    expect(screen.getByText("No runs yet.")).toBeInTheDocument()
  })
})
