import { absolutize, normalize, parsePath } from "path-data-parser"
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
    render(<AchievementBadge glyph="shields" />)
    const badge = screen.getByTestId("achievement-badge")
    const clip = badge.querySelector("clipPath")!
    const shield = badge.querySelector("path[fill]")!
    expect(shield.closest("[clip-path]")).toHaveAttribute("clip-path", "url(#" + clip.id + ")")
    const segments = normalize(absolutize(parsePath(shield.getAttribute("d")!)))
    const starts = segments.filter(({ key }) => key === "M").map(({ data }) => data[0])
    expect(starts).toHaveLength(2)
    expect(starts[0]).toBeLessThan(50)
    expect(starts[1]).toBeGreaterThan(50)
    const xs = segments.flatMap(({ data }) => data.filter((_, index) => index % 2 === 0))
    expect(Math.min(...xs)).toBeGreaterThanOrEqual(10)
    expect(Math.max(...xs)).toBeLessThanOrEqual(90)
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
    for (const badge of screen.getAllByTestId("achievement-badge")) {
      const references = [...badge.innerHTML.matchAll(/url\(#([^)]+)\)/g)]
      expect(references.length).toBeGreaterThan(0)
      for (const [, id] of references) expect(badge).toContainElement(document.getElementById(id))
    }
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
      // A padlock has a body below the center and a smaller opening above it.
      const outlines = [...badge.querySelectorAll("path")].map((path) => normalize(absolutize(parsePath(path.getAttribute("d")!))))
      expect(
        outlines.some((outline) => {
          const opening = outline.findIndex(({ key }, index) => index > 0 && key === "M")
          if (opening < 0) return false
          const body = outline.slice(0, opening).map(({ data }) => data.at(-1))
          const hole = outline.slice(opening).map(({ data }) => data.at(-1))
          return body.some((y) => y != null && y > 70) && hole.every((y) => y == null || y < 60)
        })
      ).toBe(true)
    }
  })

  it("does not expose hidden artwork", () => {
    render(<AchievementBadge glyph="x" state="hidden" />)
    const badge = screen.getByTestId("achievement-badge")
    expect(badge).not.toHaveAttribute("data-glyph")
    expect(badge.querySelectorAll("text")).toHaveLength(0)
  })
})
