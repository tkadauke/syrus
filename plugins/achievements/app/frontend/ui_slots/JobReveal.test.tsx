import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import JobReveal from "./JobReveal"

const pendingUnlock = {
  id: 7,
  key: "honor.initium",
  version: 1,
  scope: "user",
  category: "landing",
  rarity: "bronze",
  visibility: "visible",
  presentation: { title_key: "achievements:honor.initium.title" },
  unlocked_at: "2026-11-24T10:00:00Z",
  acknowledged: false,
  acknowledged_at: null
}

function renderReveal() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, retryDelay: 0 } } })
  const view = render(
    <QueryClientProvider client={client}>
      <JobReveal job_id={42} />
    </QueryClientProvider>
  )
  return { ...view, client }
}

afterEach(() => vi.restoreAllMocks())

describe("JobReveal", () => {
  it("reveals a pending unlock for the Job and acknowledges it through the shared API", async () => {
    const fetchMock = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = String(input)
      if (url.includes("/pending")) return jsonResponse({ achievements: [pendingUnlock] })
      return jsonResponse({ achievement: { ...pendingUnlock, acknowledged: true } })
    })
    renderReveal()

    expect(await screen.findByRole("dialog", { name: "Initium" })).toBeInTheDocument()
    const requests = () => fetchMock.mock.calls.map(([url]) => new URL(String(url), window.location.origin))
    await waitFor(() => expect(requests().map((url) => url.pathname)).toContain("/api/v1/app/achievements/7/acknowledge"))
    const pending = requests().find((url) => url.pathname === "/api/v1/app/achievements/pending")
    expect(Object.fromEntries(pending!.searchParams)).toMatchObject({ subject_type: "job", subject_id: "42" })

    fireEvent.click(screen.getByRole("button", { name: "Continue" }))
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  })

  it.each([200, 500])("renders nothing after an empty or failed pending request (%i)", async (status) => {
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ achievements: [] }, status))
    const { container, client } = renderReveal()
    await waitFor(() =>
      expect(
        client
          .getQueryCache()
          .getAll()
          .map((query) => query.state.status)
      ).toContain(status === 200 ? "success" : "error")
    )
    expect(container).toBeEmptyDOMElement()
    expect(screen.queryByRole("dialog")).toBeNull()
  })
})
