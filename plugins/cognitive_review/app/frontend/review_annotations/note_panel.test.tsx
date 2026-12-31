import { QueryClient, QueryClientProvider, useQuery } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import CognitiveReviewNotePanel from "./note_panel"

const openNote = {
  end_line: 4,
  job_id: 1,
  note_id: 7,
  open_unhandled: true,
  path: "app/models/job.rb",
  side: "new" as const,
  start_line: 4,
  title: "Review this change"
}

const handledNote = { ...openNote, handled: true, open_unhandled: false, state: "acknowledged" }
const historicalKey = ["jobs", "1", "diff_review_versions", 23] as const
const siblingKey = ["jobs", "1", "diff_review_versions", 24] as const
const otherJobKey = ["jobs", "2", "diff_review_versions", 41] as const

function HistoricalNote({ fetchVersion }: { fetchVersion: () => Promise<typeof handledNote> }) {
  const version = useQuery({
    initialData: openNote,
    queryFn: fetchVersion,
    queryKey: historicalKey,
    staleTime: Infinity
  })

  return <CognitiveReviewNotePanel item={{ component: "cognitive_review/note_panel", props: version.data }} surface="sidebar" />
}

describe("CognitiveReviewNotePanel query reconciliation", () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it("keeps acknowledgement hidden after refreshing only this job's historical versions", async () => {
    let acknowledged = false
    vi.stubGlobal("fetch", async (url: string, init?: RequestInit) => {
      if (url === "/api/v1/app/jobs/1/review_notes/7/acknowledge" && init?.method === "POST") {
        acknowledged = true
        return Response.json({ note: handledNote })
      }
      return new Response(null, { status: 404 })
    })
    const fetchVersion = async () => {
      if (!acknowledged) throw new Error("Historical version requested before acknowledgement")
      return handledNote
    }
    const otherJobFetch = vi.fn().mockResolvedValue(openNote)
    const client = new QueryClient({ defaultOptions: { mutations: { retry: false }, queries: { retry: false } } })
    client.setQueryData(otherJobKey, openNote)
    client.setQueryDefaults(otherJobKey, { queryFn: otherJobFetch, staleTime: Infinity })
    client.setQueryData(siblingKey, openNote)

    render(
      <MemoryRouter>
        <QueryClientProvider client={client}>
          <HistoricalNote fetchVersion={fetchVersion} />
        </QueryClientProvider>
      </MemoryRouter>
    )

    fireEvent.click(screen.getByRole("button", { name: "Acknowledge" }))

    expect(await screen.findByText("Acknowledged")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Acknowledge" })).not.toBeInTheDocument()
    expect(client.getQueryData(historicalKey)).toEqual(handledNote)
    expect(client.getQueryState(siblingKey)?.isInvalidated).toBe(true)
    expect(otherJobFetch).not.toHaveBeenCalled()
    expect(client.getQueryState(otherJobKey)?.isInvalidated).toBe(false)
  })
})
