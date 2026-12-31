import { render, screen, within } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { DeploysList } from "./DeploysList"

describe("DeploysList", () => {
  it("renders nothing without deploys", () => {
    render(<DeploysList deploys={[]} label="Deploys" />)

    expect(screen.queryByRole("list", { name: "Deploys" })).not.toBeInTheDocument()
  })

  it("shows each deploy's revision change and how it was learned, and a first revision alone", () => {
    render(
      <DeploysList
        deploys={[
          { id: 1, old_revision: "r1", new_revision: "r2", source: "detected", occurred_at: "2026-12-23T09:00:00Z" },
          { id: 2, old_revision: null, new_revision: "r3", source: "announced", occurred_at: "2026-12-23T10:00:00Z" }
        ]}
        label="Deploys since the last passing run"
      />
    )

    const list = screen.getByRole("list", { name: "Deploys since the last passing run" })
    const items = within(list).getAllByRole("listitem")
    expect(items).toHaveLength(2)
    expect(within(items[0]).getByText("r1 → r2")).toBeInTheDocument()
    expect(within(items[0]).getByText("detected")).toBeInTheDocument()
    expect(within(items[1]).getByText("r3")).toBeInTheDocument()
    expect(within(items[1]).getByText("announced")).toBeInTheDocument()
  })
})
