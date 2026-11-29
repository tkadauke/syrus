import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { ACHIEVEMENT_GLYPHS, AchievementBadge } from "./AchievementBadge"

describe("AchievementBadge", () => {
  it("selects every approved emblem from stable glyph metadata", () => {
    render(
      <>
        {ACHIEVEMENT_GLYPHS.map((glyph) => (
          <AchievementBadge glyph={glyph} key={glyph} />
        ))}
      </>
    )
    expect(screen.getAllByTestId("achievement-badge").map((badge) => badge.dataset.glyph)).toEqual(ACHIEVEMENT_GLYPHS)
  })

  it("keeps the paired shields within the medallion safe margin", () => {
    const { container } = render(<AchievementBadge glyph="shields" />)
    const shield = container.querySelector('[data-glyph="shields"] g > path')
    expect(shield).toHaveAttribute("d", expect.stringContaining("m29 27"))
    expect(shield).toHaveAttribute("d", expect.stringContaining("Zm42"))
    expect(shield?.parentElement?.getAttribute("clip-path")).toMatch(/^url\(#honor-clip-/)
  })

  it("uses unique SVG definition ids for every rendered badge", () => {
    const { container } = render(
      <>
        <AchievementBadge glyph="torch" />
        <AchievementBadge glyph="torch" />
      </>
    )
    const ids = [...container.querySelectorAll("defs [id]")].map((definition) => definition.id)
    expect(new Set(ids).size).toBe(ids.length)
    expect(ids).toHaveLength(10)
  })

  it("supports all metal tiers and a non-color locked treatment", () => {
    render(
      <>
        {["bronze", "silver", "gold", "imperial"].map((rarity) => (
          <AchievementBadge glyph="eye" key={rarity} rarity={rarity} state="locked" />
        ))}
      </>
    )
    for (const badge of screen.getAllByTestId("achievement-badge")) {
      expect(badge).toHaveAttribute("data-state", "locked")
      expect(badge.querySelector('path[d^="M35 51"]')).toBeInTheDocument()
    }
  })

  it("does not expose hidden artwork", () => {
    render(<AchievementBadge glyph="x" state="hidden" />)
    const badge = screen.getByTestId("achievement-badge")
    expect(badge).not.toHaveAttribute("data-glyph")
    expect(badge.querySelectorAll("text")).toHaveLength(0)
  })
})
