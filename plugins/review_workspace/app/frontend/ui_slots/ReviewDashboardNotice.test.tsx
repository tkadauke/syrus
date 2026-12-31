import "@testing-library/jest-dom/vitest"
import { render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it } from "vitest"
import ReviewDashboardNotice from "./ReviewDashboardNotice"

describe("ReviewDashboardNotice", () => {
  it("links an actionable count to the independently owned Review route", () => {
    render(
      <MemoryRouter>
        <ReviewDashboardNotice count={5} />
      </MemoryRouter>
    )

    expect(screen.getByText("5 Jobs are ready for your review.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Start review" })).toHaveAttribute("href", "/review")
  })

  it.each([
    [1, "Review 1 Job"],
    [10, "Review 10 Jobs"]
  ] as const)("links the compact count of %i once", (count, label) => {
    render(
      <MemoryRouter>
        <ReviewDashboardNotice compact count={count} prefix="/app-shell" />
      </MemoryRouter>
    )
    expect(screen.getByRole("link", { name: label })).toHaveAttribute("href", "/app-shell/review")
    expect(screen.queryByRole("link", { name: "Start review" })).toBeNull()
  })

  it.each([true, false])("renders nothing without actionable Jobs (compact %s)", (compact) => {
    const { container } = render(
      <MemoryRouter>
        <ReviewDashboardNotice compact={compact} count={0} />
      </MemoryRouter>
    )

    expect(container).toBeEmptyDOMElement()
  })
})
