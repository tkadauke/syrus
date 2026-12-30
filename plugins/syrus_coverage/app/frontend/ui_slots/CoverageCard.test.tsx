import { fireEvent, render, screen, within } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { CoverageArtifact } from "@app/api/jobs"
import CoverageCard from "./CoverageCard"

const fullCoverage: CoverageArtifact = {
  summary: { lines_pct: 85.2, branches_pct: 72.1, functions_pct: 91.0 },
  files: {
    "app/models/user.rb": { lines_pct: 95.0, branches_pct: 88.0 },
    "app/models/post.rb": { lines_pct: 55.0, branches_pct: null },
    "app/services/runner.rb": { lines_pct: 71.0, branches_pct: 60.0 }
  },
  pr_delta: { covered: 45, total: 50, pct: 90.0, uncovered_files: [] },
  threshold_miss: false,
  hit_map_attached: true,
  coverage_unavailable: false
}

describe("CoverageCard", () => {
  it("renders the coverage summary badges when summary data is present", () => {
    const { container } = render(<CoverageCard coverage={fullCoverage} />)

    expect(container).toHaveTextContent(/Lines\s*85\.2%/)
    expect(container).toHaveTextContent(/Branches\s*72\.1%/)
    expect(container).toHaveTextContent(/Functions\s*91\.0%/)
  })

  it("renders coverage-unavailable message instead of summary when coverage_unavailable is true", () => {
    render(<CoverageCard coverage={{ ...fullCoverage, coverage_unavailable: true }} />)

    expect(screen.queryByRole("button", { name: /show .*files/i })).not.toBeInTheDocument()
    expect(screen.queryByText("Lines")).not.toBeInTheDocument()
    expect(screen.getByText(/not available/i)).toBeInTheDocument()
  })

  it("renders the PR delta row when pr_delta.total > 0", () => {
    render(<CoverageCard coverage={fullCoverage} />)

    expect(screen.getByText(/PR delta/i)).toBeVisible()
    expect(screen.getByText(/45\/50 changed lines covered/)).toBeVisible()
  })

  it("omits the PR delta row when pr_delta.total is 0", () => {
    render(<CoverageCard coverage={{ ...fullCoverage, pr_delta: { covered: 0, total: 0, pct: null, uncovered_files: [] } }} />)

    expect(screen.queryByText(/PR delta/i)).not.toBeInTheDocument()
  })

  it("omits the PR delta row when pr_delta is absent", () => {
    render(<CoverageCard coverage={{ ...fullCoverage, pr_delta: undefined }} />)

    expect(screen.queryByText(/PR delta/i)).not.toBeInTheDocument()
  })

  it("shows green threshold status when threshold_miss is false and summary is present", () => {
    render(<CoverageCard coverage={fullCoverage} />)

    expect(screen.getByText("✓")).toBeVisible()
    expect(screen.getByText(/thresholds met/i)).toBeInTheDocument()
  })

  it("shows red threshold status when threshold_miss is true", () => {
    render(<CoverageCard coverage={{ ...fullCoverage, threshold_miss: true }} />)

    expect(screen.getByText("✗")).toBeVisible()
    expect(screen.getByText(/below threshold/i)).toBeInTheDocument()
  })

  it("shows threshold detail rows when threshold_miss_details is present", () => {
    render(
      <CoverageCard
        coverage={{
          ...fullCoverage,
          threshold_miss: true,
          threshold_miss_details: {
            lines_pct: 75.0,
            threshold_lines: 80,
            pr_delta_pct: null,
            threshold_pr_lines: null
          }
        }}
      />
    )

    expect(screen.getByRole("definition")).toHaveTextContent("75.0%")
    expect(screen.getByRole("definition")).toHaveTextContent("threshold: 80%")
  })

  it("shows the hit map available hint when hit_map_attached is true", () => {
    render(<CoverageCard coverage={fullCoverage} />)

    expect(screen.getByText(/hit.*data available/i)).toBeInTheDocument()
  })

  it("omits the hit map hint when hit_map_attached is false", () => {
    render(<CoverageCard coverage={{ ...fullCoverage, hit_map_attached: false }} />)

    expect(screen.queryByText(/hit.*data available/i)).not.toBeInTheDocument()
  })

  it("shows a file count button that expands to the file table", () => {
    render(<CoverageCard coverage={fullCoverage} />)

    expect(screen.queryByRole("table")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: /show 3 files/i }))
    expect(screen.getByRole("table")).toBeInTheDocument()
  })

  it("sorts files ascending by lines_pct in the expanded table", () => {
    render(<CoverageCard coverage={fullCoverage} />)

    fireEvent.click(screen.getByRole("button", { name: /show 3 files/i }))

    const rows = within(screen.getByRole("table")).getAllByRole("row", { name: /\.rb/ })
    expect(rows.map((row) => within(row).getByRole("cell", { name: /\.rb/ }).textContent)).toEqual([
      "app/models/post.rb",
      "app/services/runner.rb",
      "app/models/user.rb"
    ])
  })

  it("collapses the file table when the button is clicked again", () => {
    render(<CoverageCard coverage={fullCoverage} />)

    const btn = screen.getByRole("button", { name: /show 3 files/i })
    fireEvent.click(btn)
    expect(screen.getByRole("table")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: /hide files/i }))
    expect(screen.queryByRole("table")).not.toBeInTheDocument()
  })

  it("omits the file table toggle when there are no files", () => {
    render(<CoverageCard coverage={{ summary: { lines_pct: 90, branches_pct: null, functions_pct: null }, files: {} }} />)

    expect(screen.queryByRole("button", { name: /show .*files/i })).not.toBeInTheDocument()
  })

  function renderProjects() {
    render(
      <CoverageCard
        coverage={{
          ...fullCoverage,
          projects: [
            {
              project: { id: "repo", label: "Rails", path: "", owner_config_path: ".syrus.yml", target_label: "//:coverage" },
              summary: { lines_pct: 85.2, branches_pct: 72.1, functions_pct: null },
              pr_delta: { covered: 4, total: 5, pct: 80.0, uncovered_files: [] },
              threshold_miss: false
            },
            {
              project: { id: "desktop", label: "Desktop", path: "desktop", owner_config_path: "desktop/.syrus.yml", target_label: "//desktop:coverage" },
              summary: { lines_pct: 55.0, branches_pct: null, functions_pct: null },
              pr_delta: { covered: 1, total: 2, pct: 50.0, uncovered_files: [] },
              threshold_miss: true
            }
          ]
        }}
      />
    )
  }

  it("renders per-project coverage rows when multiple projects are present", () => {
    renderProjects()

    const table = within(screen.getByRole("table"))
    expect(table.getByRole("row", { name: /Rails.*thresholds met/i })).toBeVisible()
    expect(table.getByRole("row", { name: /Desktop desktop.*Below threshold/ })).toBeVisible()
  })

  it("allows horizontal scrolling for wide project tables", () => {
    renderProjects()

    // JSDOM has no layout engine, so check the overflow policy separately.
    const table = screen.getByTestId("coverage-project-table")
    expect(table).toHaveClass("overflow-x-auto")
    expect(table).not.toHaveClass("overflow-hidden")
  })

  it("uses a dash for null summary values", () => {
    const { container } = render(<CoverageCard coverage={{ summary: { lines_pct: null, branches_pct: null, functions_pct: null } }} />)

    expect(container).toHaveTextContent(/Lines\s*—/)
    expect(container).toHaveTextContent(/Branches\s*—/)
    expect(container).toHaveTextContent(/Functions\s*—/)
  })
})
