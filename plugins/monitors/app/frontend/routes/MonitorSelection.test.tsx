import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { targetRecord } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

afterEach(() => vi.restoreAllMocks())

describe("Monitors bookmarks", () => {
  it.each(["targets", "modules"])("selects only the requested %s row on a fresh load without editing", async (collection) => {
    const entries = [
      { id: 1, name: "first" },
      { id: 17, name: "wanted" }
    ]
    const payload =
      collection === "targets"
        ? { targets: entries.map(targetRecord), credentials: [], repositories: [] }
        : { modules: entries.map((entry) => ({ ...entry, description: null, version_number: null, source: null, updated_at: null })) }
    const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MemoryRouter initialEntries={[`/monitors/${collection}/17`]}>
          <MonitorsPage />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const selected = (await screen.findByText("wanted")).closest("li")
    expect(selected).toHaveFocus()
    expect(selected).toHaveAttribute("aria-current", "location")
    expect(screen.getByText("first").closest("li")).not.toHaveAttribute("aria-current")
    expect(screen.queryByRole("form")).not.toBeInTheDocument()
    for (const [url, init] of fetch.mock.calls) {
      expect(String(url)).toBe(`/api/v1/app/monitors/${collection}`)
      expect(init?.method ?? "GET").toBe("GET")
    }
  })
})
