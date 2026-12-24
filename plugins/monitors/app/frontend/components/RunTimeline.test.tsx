import { render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it } from "vitest"
import { historyPayload, historyRun } from "../monitorsFixtures"
import { RunTimeline } from "./RunTimeline"

function renderTimeline(runs = historyPayload().runs) {
  render(
<<<<<<< HEAD
    <MemoryRouter initialEntries={["/monitors/1"]}>
=======
    <MemoryRouter initialEntries={["/admin/monitors/1"]}>
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
      <RunTimeline runs={runs} />
    </MemoryRouter>
  )
}

describe("RunTimeline", () => {
  it("marks each run as a pass, flake or failure, oldest on the left, each opening its inspector", () => {
    renderTimeline()

    const marks = within(screen.getByTestId("run-timeline")).getAllByRole("link")
    expect(marks.map((mark) => mark.getAttribute("data-kind"))).toEqual(["passed", "passed", "flaked", "failed"])
    expect(marks[3]).toHaveAttribute("aria-label", "Run #53: Failed")
<<<<<<< HEAD
    expect(marks[3]).toHaveAttribute("href", "/monitors/runs/53")
=======
    expect(marks[3]).toHaveAttribute("href", "/admin/monitors/runs/53")
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
    expect(marks[2]).toHaveAttribute("aria-label", "Run #52: Flaked")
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
