import { render, screen, within } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { historyPayload } from "../monitorsFixtures"
import { StepDurationChart } from "./StepDurationChart"

describe("StepDurationChart", () => {
  it("draws one chart per step with a point per run, red where the step did not pass", () => {
    render(<StepDurationChart series={historyPayload().step_durations} />)

    const chart = screen.getByRole("img", { name: "Duration of step health over the last 3 runs" })
    const dots = Array.from(chart.querySelectorAll("circle"))
    expect(dots.map((dot) => dot.getAttribute("data-outcome"))).toEqual(["passed", "passed", "timeout"])
    expect(dots[2]).toHaveClass("fill-danger")
    expect(dots[0]).toHaveClass("fill-success")
    expect(dots[2].querySelector("title")).toHaveTextContent("#53 · 5.0 s · Timed out")
    expect(screen.getByText("latest 5.0 s · max 5.0 s")).toBeInTheDocument()
  })

  it("plots the oldest run on the left and the highest duration at the top", () => {
    render(<StepDurationChart series={historyPayload().step_durations} />)

    const dots = Array.from(screen.getByRole("img", { name: "Duration of step health over the last 3 runs" }).querySelectorAll("circle"))
    const xs = dots.map((dot) => Number(dot.getAttribute("cx")))
    const ys = dots.map((dot) => Number(dot.getAttribute("cy")))
    expect(xs).toEqual([...xs].sort((a, b) => a - b))
    expect(Math.min(...ys)).toBe(ys[2])
  })

  it("renders a lone point without a line and keeps each step on its own chart", () => {
    render(
      <StepDurationChart
        series={[
          { step_id: "a", points: [{ run_id: 1, at: null, duration_ms: 50, outcome: "passed" }] },
          { step_id: "b", points: [{ run_id: 1, at: null, duration_ms: 900, outcome: "passed" }] }
        ]}
      />
    )

    const group = screen.getByRole("group", { name: "Duration of each step over time" })
    for (const step of ["a", "b"]) {
      expect(within(group).getByRole("img", { name: `Duration of step ${step} over the last 1 runs` })).toBeInTheDocument()
    }
    expect(group.querySelector("polyline")).toBeNull()
  })

  it("says so when nothing was recorded", () => {
    render(<StepDurationChart series={[]} />)

    expect(screen.getByText("No step durations recorded yet.")).toBeInTheDocument()
  })
})
