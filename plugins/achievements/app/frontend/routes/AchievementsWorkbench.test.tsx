import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "@app/i18n"
import { jsonResponse } from "@app/testSupport"
import type { WorkbenchCatalog, WorkbenchDefinition } from "../api/workbench"
import { ACHIEVEMENT_GLYPHS } from "../components/AchievementBadge"
import AchievementsWorkbench from "./AchievementsWorkbench"

const html2canvas = vi.hoisted(() => vi.fn())
vi.mock("html2canvas-pro", () => ({ default: html2canvas }))

function definition(overrides: Partial<WorkbenchDefinition>): WorkbenchDefinition {
  return {
    key: "honor.initium",
    version: 1,
    scope: "user",
    trigger: "job.closed",
    evaluator: "Achievements::Evaluators::FirstOccurrence",
    subject_kinds: ["job"],
    visibility: "visible",
    category: "landing",
    rarity: "bronze",
    presentation: {
      title_key: "achievements:honor.initium.title",
      description_key: "achievements:honor.initium.description",
      inscription_key: "achievements:honor.initium.inscription",
      glyph: "torch"
    },
    implementation_status: "implemented",
    ...overrides
  }
}

const catalog: WorkbenchCatalog = {
  definitions: [
    definition({}),
    definition({
      key: "honor.sine_macula",
      scope: "instance",
      trigger: "epic.upserted",
      category: "milestone",
      rarity: "gold",
      presentation: { title_key: "achievements:honor.sine_macula.title" }
    }),
    definition({
      key: "example.secret_milestone",
      scope: "instance",
      visibility: "hidden",
      category: "milestone",
      rarity: "imperial",
      implementation_status: "planned",
      presentation: { title_key: "achievements:example.secret_milestone.title" }
    })
  ],
  problems: [],
  vocabulary: {
    scope: ["instance", "user"],
    category: ["landing", "milestone"],
    rarity: ["bronze", "gold", "imperial"],
    visibility: ["visible", "hidden"],
    implementation_status: ["implemented", "partial", "planned"],
    trigger: ["epic.upserted", "job.closed"]
  }
}

const discussionRequest = vi.fn<typeof fetch>()

function renderPage(path = "/admin/achievements_workbench", response: () => Response = () => jsonResponse(catalog)) {
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (String(input) === "/api/v1/app/admin/achievements/workbench") return response()
    return discussionRequest(input, init)
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[path]}>
        <AchievementsWorkbench />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(async () => {
  vi.restoreAllMocks()
  html2canvas.mockReset()
  discussionRequest.mockReset()
  await i18n.changeLanguage("en")
})

describe("AchievementsWorkbench", () => {
  it("enumerates every registered definition, including hidden ones", async () => {
    renderPage()
    const list = await screen.findByRole("navigation", { name: "Achievement definitions" })
    for (const definition of catalog.definitions) {
      expect(within(list).getByRole("link", { name: (name) => name.startsWith(definition.key) })).toBeInTheDocument()
    }
    const total = catalog.definitions.length
    expect(screen.getByText("Showing " + total + " of " + total + " definitions")).toBeInTheDocument()
    expect(within(list).getByText("Planned")).toBeInTheDocument()
  })

  it.each([
    ["scope", "instance"],
    ["category", "landing"],
    ["rarity", "imperial"],
    ["trigger", "epic.upserted"],
    ["visibility", "hidden"],
    ["implementation_status", "planned"]
  ] as const)("filters by %s", async (field, value) => {
    renderPage("/admin/achievements_workbench?" + new URLSearchParams({ [field]: value }))
    const list = await screen.findByRole("navigation", { name: "Achievement definitions" })
    const expected = catalog.definitions.filter((definition) => definition[field] === value)
    expect(
      within(list)
        .getAllByRole("link")
        .map((link) => link.textContent)
    ).toEqual(expected.map(({ key }) => expect.stringContaining(key)))
  })

  it("explains an empty filter result", async () => {
    renderPage("/admin/achievements_workbench?scope=user&rarity=imperial")
    expect(await screen.findByText("No definitions match these filters.")).toBeInTheDocument()
  })

  it("renders the selected fixture through the production badge, card, and reveal markup", async () => {
    renderPage()
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    const card = within(preview).getByRole("listitem")
    expect(within(preview).getByRole("heading", { name: "Initium", level: 2 })).toBeInTheDocument()
    const reveal = within(preview).getByTestId("achievement-reveal")
    for (const surface of [card, reveal]) {
      expect(within(surface).getByRole("heading", { name: "Initium" })).toBeInTheDocument()
      expect(within(surface).getByText("Primum opus perfectum")).toBeInTheDocument()
      expect(within(surface).getByTestId("achievement-badge")).toHaveAttribute("data-glyph", "torch")
    }
  })

  it("keeps every emblem combination in a collapsed catalog after the selected preview", async () => {
    renderPage("/admin/achievements_workbench?definition=honor.sine_macula&state=locked")
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    expect(screen.queryByTestId("workbench-emblem-catalog")).not.toBeInTheDocument()
    const badges = within(preview).getByTestId("workbench-badges")
    const card = within(preview).getByRole("listitem")
    const reveal = within(preview).getByTestId("achievement-reveal")
    expect(badges).toAppearBefore(card)
    expect(card).toAppearBefore(reveal)

    const expected = ACHIEVEMENT_GLYPHS.flatMap((glyph) =>
      ["bronze", "silver", "gold", "imperial"].flatMap((rarity) =>
        ["instance", "user"].flatMap((scope) => ["unlocked", "locked", "hidden"].map((state) => `${glyph}:${rarity}:${scope}:${state}`))
      )
    ).sort()
    const toggle = screen.getByRole("button", { name: `All emblem variants (${expected.length})`, expanded: false })
    expect(preview).not.toContainElement(toggle)
    expect(reveal).toAppearBefore(toggle)
    fireEvent.click(screen.getByRole("button", { name: "Start phase" }))
    fireEvent.click(toggle)
    expect(toggle).toHaveAttribute("aria-expanded", "true")
    const catalog = screen.getByTestId("workbench-emblem-catalog")
    expect(preview).not.toContainElement(catalog)
    expect(toggle).toAppearBefore(catalog)
    const actual = within(catalog)
      .getAllByTestId("achievement-badge")
      .map((badge) => {
        // Hidden badges conceal their glyph, so identify the intended combination from the catalog entry.
        const entry = badge.parentElement?.closest<HTMLElement>("[data-glyph][data-rarity][data-scope][data-state]")
        expect(entry).toBeInTheDocument()
        const { glyph, rarity, scope, state } = entry!.dataset
        const combination = `${glyph}:${rarity}:${scope}:${state}`
        expect(badge.dataset.rarity, combination).toBe(rarity)
        expect(badge.dataset.scope, combination).toBe(scope)
        expect(badge.dataset.state, combination).toBe(state)
        expect(badge.dataset.glyph, combination).toBe(state === "hidden" ? undefined : glyph)
        return combination
      })
      .sort()
    expect(actual).toEqual(expected)

    fireEvent.click(toggle)
    expect(toggle).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByTestId("workbench-emblem-catalog")).not.toBeInTheDocument()
    const selectedCard = within(screen.getByLabelText(/Preview at .* pixels wide/)).getByRole("listitem")
    expect(selectedCard).toHaveTextContent("Sine Macula")
    expect(selectedCard).toHaveTextContent("Locked")
    expect(screen.getByRole("button", { name: "Start phase", pressed: true })).toBeInTheDocument()
  })

  it("shows the selected gold emblem in the same preview and live ceremony", async () => {
    renderPage("/admin/achievements_workbench?definition=honor.sine_macula")
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    const badges = within(within(preview).getByTestId("workbench-badges")).getAllByTestId("achievement-badge")
    for (const badge of badges) expect(badge).toHaveAttribute("data-rarity", "gold")
    fireEvent.click(screen.getByRole("button", { name: "Play reveal" }))
    const dialog = await screen.findByRole("dialog", { name: "Sine Macula" })
    expect(within(dialog).getByTestId("achievement-badge")).toHaveAttribute("data-rarity", "gold")
  })

  it.each(["locked", "unlocked", "acknowledged", "reset"])("shows the %s state", async (state) => {
    renderPage("/admin/achievements_workbench?state=" + state)
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    const card = within(within(preview).getByRole("listitem"))
    if (state === "locked") {
      expect(card.getByText("Locked")).toBeInTheDocument()
      expect(card.queryByRole("button")).toBeNull()
    } else {
      expect(card.getByRole("button", { name: "Replay Initium" })).toBeInTheDocument()
      if (state === "acknowledged") expect(card.queryByText("New")).toBeNull()
      else expect(card.getByText("New")).toBeInTheDocument()
    }
  })

  it("keeps a hidden definition's copy out of its locked fixture", async () => {
    renderPage("/admin/achievements_workbench?definition=example.secret_milestone&state=locked")
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    expect(within(preview).getByRole("listitem")).not.toHaveTextContent("Secret milestone")
    expect(within(preview).getByRole("listitem")).toHaveTextContent("Hidden achievement")
  })

  it("applies responsive viewport presets to the preview frame", async () => {
    renderPage("/admin/achievements_workbench?viewport=phone")
    const preview = await screen.findByLabelText("Preview at 390 pixels wide")
    expect(preview.style.width).toBe("390px")
    const frame = preview.querySelector("[data-phase]")
    expect(frame).toContainElement(within(preview).getByTestId("achievement-reveal"))
    expect(frame).toHaveClass("overflow-hidden")
  })

  it("forces reduced or full motion regardless of the system setting", async () => {
    renderPage("/admin/achievements_workbench?motion=reduced")
    expect(within(await screen.findByLabelText(/Preview at .* pixels wide/)).getByTestId("achievement-reveal")).toHaveAttribute("data-reduced-motion", "true")
  })

  it("replays animation phases", async () => {
    renderPage("/admin/achievements_workbench?motion=full")
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    const phase = () => preview.querySelector("[data-phase]")
    expect(phase()).toHaveAttribute("data-phase", "end")

    fireEvent.click(screen.getByRole("button", { name: "Start phase" }))
    await waitFor(() => expect(phase()).toHaveAttribute("data-phase", "start"))
    fireEvent.click(screen.getByRole("button", { name: "Replay animation" }))
    await waitFor(() => expect(phase()).toHaveAttribute("data-phase", "end"))
  })

  it("plays stacked reveals through the production queue, one at a time", async () => {
    renderPage()
    fireEvent.click(await screen.findByRole("button", { name: "Play 3 stacked reveals" }))
    expect(await screen.findByRole("dialog")).toBeInTheDocument()
    expect(screen.getByText("1 of 3")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Next" }))
    expect(await screen.findByText("2 of 3")).toBeInTheDocument()
  })

  it("explains that sound testing is unavailable while production has no sound", async () => {
    renderPage()
    expect(await screen.findByText("Reveals have no sound yet, so there is nothing to test.")).toBeInTheDocument()
  })

  it("shows an unavailable notice (not an error) when the workbench is gated off", async () => {
    renderPage("/admin/achievements_workbench", () => jsonResponse({ error: { code: "workbench_unavailable", message: "no" } }, 404))
    expect(await screen.findByText("The workbench is available only while the Achievements and Syrus Dev plugins are both enabled.")).toBeInTheDocument()
  })

  it("has no sound or media elements and exposes labelled controls", async () => {
    renderPage()
    const preview = await screen.findByLabelText(/Preview at .* pixels wide/)
    expect(preview.querySelector("audio, video")).toBeNull()
    expect(screen.getByRole("navigation", { name: "Fixture state" })).toBeInTheDocument()
    expect(screen.getByRole("navigation", { name: "Viewport" })).toBeInTheDocument()
    expect(screen.getByRole("navigation", { name: "Motion" })).toBeInTheDocument()
    expect(screen.getByRole("region", { name: "Details for honor.initium" })).toBeInTheDocument()
    expect(preview).toHaveAccessibleName("Preview at 1280 pixels wide")
  })

  it("localizes the page in German and Latin", async () => {
    for (const [lang, title] of [
      ["de", "Achievements-Werkbank"],
      ["la", "Officina honorum"]
    ] as const) {
      await i18n.changeLanguage(lang)
      const { unmount } = renderPage()
      expect(await screen.findByRole("heading", { name: title })).toBeInTheDocument()
      unmount()
    }
  })

  describe("Discuss with an agent", () => {
    function mockChat(id: number) {
      const requests: { message?: { text: string; attachments?: { id: number }[] }; upload?: FormDataEntryValue | null } = {}
      const path = "/api/v1/app/chats/" + id
      discussionRequest.mockImplementation(async (input, init) => {
        const url = String(input)
        if (url.startsWith("data:image/png")) return new Response(new Blob(["x"]))
        if (url === "/api/v1/app/chats") return jsonResponse({ chat: { id }, redirect_to: "/chats/" + id })
        if (url === path + "/attachments") {
          requests.upload = (init?.body as FormData).get("file")
          return jsonResponse({ id: 1, name: "a.png", mime_type: "image/png", size: 4, url: "/x" })
        }
        if (url === path + "/message") requests.message = JSON.parse(String(init?.body)).chat_message
        return jsonResponse({})
      })
      return requests
    }

    function pngCanvas() {
      return { toDataURL: () => "data:image/png;base64,AAAA" }
    }

    async function openDialog() {
      renderPage("/admin/achievements_workbench?viewport=tablet&motion=reduced&state=reset")
      fireEvent.click(await screen.findByRole("button", { name: "Discuss with an agent" }))
      return screen.findByRole("dialog")
    }

    it("starts a chat with the screenshot and structured context", async () => {
      html2canvas.mockResolvedValue(pngCanvas())
      const requests = mockChat(7)

      const dialog = await openDialog()
      expect(await within(dialog).findByAltText("Screenshot of the honor.initium preview")).toBeInTheDocument()
      fireEvent.change(within(dialog).getByLabelText("What should the agent look at?"), { target: { value: "Tune the glow" } })
      fireEvent.click(within(dialog).getByRole("button", { name: "Start chat" }))

      await waitFor(() => expect(requests.message).toBeDefined())
      const { text, attachments } = requests.message!
      expect(requests.upload).toMatchObject({ type: "image/png" })
      await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
      expect(attachments).toEqual([{ id: 1 }])
      expect(text).toContain("Tune the glow")
      const context = JSON.parse(text.split("```json\n")[1].split("\n```")[0])
      expect(context).toMatchObject({
        definition: { key: "honor.initium" },
        fixture_state: "reset",
        viewport: { id: "tablet", width: 768 },
        motion: "reduced",
        audio: { supported: false, enabled: false },
        screenshot: { attached: true },
        deep_link: expect.stringContaining("viewport=tablet")
      })
    })

    it("falls back to a screenshot-less discussion when capture fails", async () => {
      vi.spyOn(console, "error").mockImplementation(() => undefined)
      html2canvas.mockRejectedValue(new Error("tainted canvas"))
      const requests = mockChat(8)

      const dialog = await openDialog()
      expect(await within(dialog).findByRole("alert")).toHaveTextContent("The screenshot could not be captured")
      fireEvent.click(within(dialog).getByRole("button", { name: "Start chat" }))

      await waitFor(() => expect(requests.message).toBeDefined())
      expect(requests.upload).toBeUndefined()
      const { text, attachments = [] } = requests.message!
      expect(attachments).toEqual([])
      expect(text).toContain("Screenshot: not attached")
    })

    it("surfaces a chat failure and stays open", async () => {
      html2canvas.mockResolvedValue(pngCanvas())
      discussionRequest.mockImplementation(async () => jsonResponse({ error: { code: "unavailable", message: "down" } }, 503))

      const dialog = await openDialog()
      await within(dialog).findByAltText(/Screenshot of/)
      fireEvent.click(within(dialog).getByRole("button", { name: "Start chat" }))
      expect(await within(dialog).findByRole("alert")).toBeInTheDocument()
    })
  })
})
