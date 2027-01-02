import { reportFixture } from "@app/test/reportFixture"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import type { ReactNode } from "react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import ProfileHonors from "./ProfileHonors"
import InstanceAnnals from "./InstanceAnnals"

const unlock = {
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

function renderSlot(node: ReactNode) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>{node}</MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => vi.restoreAllMocks())

describe("Achievements detail slots", () => {
  it.each([
    ["Acknowledge award", "7/acknowledge"],
    ["Replay celebration", "7/replay"],
    ["Reset acknowledgments", "reset_acknowledgments"]
  ])("executes %s for the owner only", async (label, path) => {
    const { Scope, inventory } = reportFixture("achievements")
    const writes: string[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = String(input)
      if (url.endsWith("/discover")) return jsonResponse({ rows: ["acknowledge", "replay", "reset"].map((key) => ({ key })), failed: false })
      if (url.endsWith("/profiles/7")) return jsonResponse({ owner: true, achievements: [unlock] })
      writes.push(url)
      return jsonResponse({ achievement: unlock, reset: 1 })
    })
    renderSlot(
      <Scope>
        <ProfileHonors owner profile_user_id={7} />
      </Scope>
    )
    const launch = await screen.findByRole("button", { name: /Actions/ })
    await inventory([562, 563, 564])
    async function choose() {
      fireEvent.click(launch)
      fireEvent.click(await screen.findByRole("button", { name: new RegExp(label) }))
    }
    await choose()
    if (path === "reset_acknowledgments") {
      fireEvent.click(await screen.findByRole("button", { name: "Cancel" }))
      expect(writes).toEqual([])
      await choose()
      fireEvent.click(await screen.findByRole("button", { name: "Confirm" }))
    }
    await vi.waitFor(() => expect(writes).toContain("/api/v1/app/achievements/" + path))
    if (path === "7/replay") expect(await screen.findByRole("dialog", { name: "Initium" })).toBeVisible()
  })

  it("shows selected-user Honors without another user's controls", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ owner: false, achievements: [unlock] }))
    renderSlot(<ProfileHonors owner={false} profile_user_id={9} />)
    expect(await screen.findByRole("heading", { name: "Honors" })).toBeInTheDocument()
    expect(await screen.findByRole("heading", { name: "Initium" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Acknowledge/ })).toBeNull()
    expect(screen.getByRole("link", { name: "View the Annals" })).toHaveAttribute("href", "/instance#annals")
    expect(screen.getByRole("region", { name: "Honors" })).toHaveAttribute("id", "honors")
  })

  it("shows only instance Annals rows with locked treatment and retry-ready loading", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        achievements: [
          { ...unlock, id: 8, key: "honor.sine_macula", scope: "instance", rarity: "gold", presentation: { title_key: "achievements:honor.sine_macula.title" } }
        ],
        locked: [{ hidden: true, scope: "instance" }]
      })
    )
    renderSlot(<InstanceAnnals />)
    expect(await screen.findByRole("heading", { name: "Annals" })).toBeInTheDocument()
    expect(await screen.findByRole("heading", { name: "Sine Macula" })).toBeInTheDocument()
    expect(screen.getByText("Hidden achievement")).toBeInTheDocument()
    expect(screen.getByRole("region", { name: "Annals" })).toHaveAttribute("id", "annals")
    expect(vi.mocked(window.fetch).mock.calls.map(([url]) => String(url))).toContain("/api/v1/app/achievements/annals")
  })

  it("plays the reveal ceremony when an owner replays an Honor", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url.endsWith("/profiles/7")) {
        return Promise.resolve(jsonResponse({ owner: true, achievements: [{ ...unlock, acknowledged: true }] }))
      }
      return Promise.resolve(jsonResponse({ achievement: unlock }))
    })

    renderSlot(<ProfileHonors owner profile_user_id={7} />)
    fireEvent.click(await screen.findByRole("button", { name: /Replay/ }))

    expect(await screen.findByRole("dialog", { name: "Initium" })).toBeInTheDocument()
  })
})

it("selects a specific award by keyboard and searches by displayed title", async () => {
  const { Scope } = reportFixture("achievements")
  const awards = [unlock, { ...unlock, id: 8, key: "honor.post_fata_resurgo", presentation: { title_key: "achievements:honor.post_fata_resurgo.title" } }]
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = String(input)
    if (url.endsWith("/discover")) return jsonResponse({ rows: [{ key: "acknowledge" }, { key: "replay" }], failed: false })
    if (url.endsWith("/profiles/7")) return jsonResponse({ owner: true, achievements: awards })
    if (url.endsWith("/lookup")) {
      const { query } = JSON.parse(String(init?.body))
      const rows = ["Initium", "Post Fata Resurgo"].map((label, i) => ({ type: "achievement", id: String(awards[i].id), revision: "1", label }))
      return jsonResponse({ rows: rows.filter((row) => row.label.includes(query)), failed: false })
    }
    return jsonResponse({ achievement: awards.find((a) => url.endsWith("/" + a.id + "/replay")) })
  })
  renderSlot(
    <Scope>
      <ProfileHonors owner profile_user_id={7} />
    </Scope>
  )
  fireEvent.click(await screen.findByRole("button", { name: /Actions/ }))
  const search = await screen.findByRole("searchbox")
  fireEvent.keyDown(search, { key: "ArrowDown" })
  expect(search).toHaveAttribute("aria-activedescendant", screen.getByRole("button", { name: /Replay celebration/ }).id)
  fireEvent.keyDown(search, { key: "Enter" })
  const picker = await screen.findByRole("searchbox", { name: "Replay celebration" })
  const second = await screen.findByRole("button", { name: "Post Fata Resurgo" })
  fireEvent.keyDown(picker, { key: "ArrowDown" })
  expect(picker).toHaveAttribute("aria-activedescendant", second.id)
  fireEvent.keyDown(picker, { key: "ArrowUp" })
  expect(picker).toHaveAttribute("aria-activedescendant", screen.getByRole("button", { name: "Initium" }).id)
  fireEvent.change(picker, { target: { value: "Post Fata" } })
  await screen.findByRole("button", { name: "Post Fata Resurgo" })
  expect(screen.queryByRole("button", { name: "Initium" })).toBeNull()
  fireEvent.keyDown(picker, { key: "Enter" })
  expect(await screen.findByRole("dialog", { name: "Post Fata Resurgo" })).toBeVisible()
})
