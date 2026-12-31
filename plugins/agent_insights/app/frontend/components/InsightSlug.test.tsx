import { fireEvent, render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it } from "vitest"
import { setSlugReferenceRegistryForTests, type SlugReferenceRegistryEntry } from "@app/lib/slugReferenceRegistry"
import { InsightSlug } from "./InsightSlug"

const entry = (): SlugReferenceRegistryEntry => ({
  prefix: "INSIGHT",
  type: "insight",
  displayLabel: "Insight",
  copyable: true,
  linkable: true,
  previewAvailable: true,
  linkifiesGeneratedText: true,
  hrefTemplate: "/s/INSIGHT-:id",
  mobileInteractionHints: { tap: "open", long_press: "copy" },
  pluginPreviewComponent: null
})

afterEach(() => setSlugReferenceRegistryForTests(null))

describe("InsightSlug", () => {
  it("wraps INSIGHT refs with the shared slug reference card", async () => {
    setSlugReferenceRegistryForTests([entry()])

    render(
      <MemoryRouter>
        <InsightSlug slug="INSIGHT-42" />
      </MemoryRouter>
    )

    fireEvent.keyDown(screen.getByRole("button", { name: "Copy INSIGHT-42 to clipboard" }), { key: "Enter" })
    const actions = await screen.findByRole("dialog", { name: /INSIGHT-42/ })
    expect(within(actions).getByRole("link", { name: /INSIGHT-42/ })).toHaveAttribute("href", "/s/INSIGHT-42")
  })
})
