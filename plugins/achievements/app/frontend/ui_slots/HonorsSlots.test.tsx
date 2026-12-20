import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import type { ReactNode } from "react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import ProfileHonors from "./ProfileHonors"
import InstanceAnnals from "./InstanceAnnals"

const unlock = {
  id: 7,
  key: "example.first_job_landed",
  version: 1,
  scope: "user",
  category: "landing",
  rarity: "common",
  visibility: "visible",
  presentation: { title_key: "achievements:example.first_job_landed.title" },
  unlocked_at: "2026-11-24T10:00:00Z",
  acknowledged: false,
  acknowledged_at: null
}

function renderSlot(node: ReactNode) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(<QueryClientProvider client={client}><MemoryRouter>{node}</MemoryRouter></QueryClientProvider>)
}

afterEach(() => vi.restoreAllMocks())

describe("Achievements detail slots", () => {
  it("shows selected-user Honors without another user's controls", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ owner: false, achievements: [unlock], locked: [] }))
    renderSlot(<ProfileHonors owner={false} profile_user_id={9} />)
    expect(await screen.findByRole("heading", { name: "Honors" })).toBeInTheDocument()
    expect(screen.getByText("First Job landed")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Acknowledge/ })).toBeNull()
    expect(screen.getByRole("link", { name: "View the Annals" })).toHaveAttribute("href", "/instance#annals")
  })

  it("shows only instance Annals rows with locked treatment and retry-ready loading", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({
      achievements: [{ ...unlock, id: 8, key: "example.first_epic_landed", scope: "instance", presentation: { title_key: "achievements:example.first_epic_landed.title" } }],
      locked: [{ hidden: true, scope: "instance" }]
    }))
    renderSlot(<InstanceAnnals />)
    expect(await screen.findByRole("heading", { name: "Annals" })).toBeInTheDocument()
    expect(screen.getByText("First Epic landed")).toBeInTheDocument()
    expect(screen.getByText("Hidden achievement")).toBeInTheDocument()
    await waitFor(() => expect(window.fetch).toHaveBeenCalledWith("/api/v1/app/achievements/annals", expect.anything()))
  })
})
