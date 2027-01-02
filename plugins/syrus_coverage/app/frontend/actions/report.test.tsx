import { act, fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, vi } from "vitest"
import { reportFixture } from "@app/test/reportFixture"
import { jsonResponse } from "@app/testSupport"
import CoverageCard from "../ui_slots/CoverageCard"

it("previews 712 and highlights only zero-hit lines for the selected file and revision with 713", async () => {
  const { Scope, inventory, prepare, search } = reportFixture("syrus_coverage")
  function view(revision: string, enabled = true) {
    return (
      <MemoryRouter>
        <Scope enabled={enabled}>
          <CoverageCard
            workflowId={8}
            revision={revision}
            coverage={{ hit_map_attached: true, files: { "src/a.rb": { lines_pct: 50, branches_pct: null } } }}
          />
        </Scope>
      </MemoryRouter>
    )
  }
  const { rerender } = render(view("r1"))
  await inventory([712, 713])
  const stale = await prepare(712)
  rerender(view("r2"))
  expect(await stale?.execute()).toBeUndefined()
  fireEvent.click(screen.getByRole("button", { name: /Actions/ }))
  const searchBox = await screen.findByRole("searchbox")
  fireEvent.change(searchBox, { target: { value: "uncovered" } })
  fireEvent.keyDown(searchBox, { key: "Enter" })
  expect(await screen.findByRole("button", { name: "src/a.rb" })).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "← Actions" }))
  expect(screen.getByRole("searchbox")).toHaveValue("uncovered")
  fireEvent.change(screen.getByRole("searchbox"), { target: { value: "" } })
  fireEvent.click(await screen.findByRole("button", { name: /Preview coverage report/ }))
  expect(await screen.findByRole("dialog", { name: "Preview coverage report" })).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Close" }))
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ file: "src/a.rb", hit_map_attached: true, lines: { "12": 0, "13": 1 } }))
  await act(async () => {
    await (await prepare(713, "a.rb"))!.execute()
  })
  expect(fetch.mock.calls[0][0]).toBe("/api/v1/app/workflows/8/coverage_hit_map?file=src%2Fa.rb&revision=r2")
  expect(screen.getByText("12", { selector: "mark" })).toBeVisible()
  expect(screen.queryByText("13", { selector: "mark" })).toBeNull()
  const pending = await prepare(713, "src")
  rerender(view("r2", false))
  expect(await pending!.execute()).toBeUndefined()
  expect(await search()).toEqual([])
  fetch.mockRestore()
})
