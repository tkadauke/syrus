import { fireEvent, render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { resolveJobStatus } from "../lib/workStatus"
import { WorkStatusDot, WorkStatusPill, WorkStatusProgress, WorkStatusStripe } from "./WorkStatus"

describe("work status primitives", () => {
  it("moves only the arrow or only the stripe, keeping labels still", () => {
    const status = resolveJobStatus({ state: "landing" })
    const { container, rerender } = render(<WorkStatusPill status={status} />)
    expect(container.querySelector("path[data-work-motion=dock]")).toBeInTheDocument()
    expect(screen.getByText("Landing")).not.toHaveAttribute("data-work-motion")
    rerender(
      <>
        <WorkStatusStripe status={status} />
        <WorkStatusPill status={status} striped />
      </>
    )
    expect(container.querySelector("[data-work-motion=dock]")).toBeNull()
    expect(container.querySelector("[data-work-motion=fade]")).toHaveStyle({ backgroundColor: "var(--color-info)" })
    expect(container.querySelector("svg")).toHaveAttribute("aria-hidden", "true")
  })

  it.each([
    ["queued", null],
    ["running", "spin"],
    ["repairing", "spin"],
    ["triaging", "pulse"],
    ["coding", "blink"]
  ])("uses one compact icon for %s", (state, motion) => {
    const status = resolveJobStatus({ state })
    const { container } = render(
      <>
        <WorkStatusPill status={status} compact count={3} />
        <WorkStatusDot status={status} />
      </>
    )
    expect(screen.getByText("3")).toBeInTheDocument()
    expect(container.querySelectorAll("svg")).toHaveLength(1)
    expect(container.querySelectorAll("[data-work-motion]")).toHaveLength(motion ? 1 : 0)
    if (motion) expect(container.querySelector("[data-work-motion]")).toHaveAttribute("data-work-motion", motion)
    expect(container.querySelector(".bg-info-surface.text-info-text.ring-info-border")).toBeInTheDocument()
  })

  it("exposes distinct counts, a remainder and a native touch disclosure without motion", () => {
    const { container } = render(<WorkStatusProgress counts={{ queued: 1, running: 2, landing: 1 }} total={5} />)
    const summary = screen.getByLabelText("Queued · 1 of 5, Running · 2 of 5, Landing · 1 of 5, Pending · 1 of 5")
    expect(Array.from(summary.firstElementChild!.children, (el) => (el as HTMLElement).style.width)).toEqual(["20%", "40%", "20%", "20%"])
    expect(container.querySelector("[data-work-motion]")).toBeNull()
    summary.focus()
    expect(summary).toHaveFocus()
    fireEvent.click(summary)
    expect(summary.parentElement).toHaveAttribute("open")
  })

  it("handles empty, stale totals and restricted progress", () => {
    const { rerender } = render(<WorkStatusProgress counts={{}} total={0} />)
    expect(screen.getByText("No Jobs")).toBeInTheDocument()
    rerender(<WorkStatusProgress counts={{ merged: 4 }} total={2} />)
    expect(screen.getByLabelText("Merged · 4 of 4")).toBeInTheDocument()
    rerender(<WorkStatusProgress restricted counts={{ merged: 4 }} total={5} />)
    expect(screen.getByText("Restricted")).toBeInTheDocument()
    expect(screen.queryByText(/Merged/)).toBeNull()
  })
})
