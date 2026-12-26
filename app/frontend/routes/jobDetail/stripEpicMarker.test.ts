import { describe, expect, it } from "vitest"
import { stripEpicMarker } from "../../lib/stripEpicMarker"

describe("stripEpicMarker", () => {
  it("removes an inline epic reference marker", () => {
    expect(stripEpicMarker("<!-- syrus-epic: #7847 -->\n## Context\nBody")).toBe("## Context\nBody")
  })

  it("removes multi-line and declaration markers but keeps other comments", () => {
    expect(stripEpicMarker("Intro\n<!--\nsyrus-epic\nEpic: Name\n-->\nRest <!-- keep -->")).toBe("Intro\nRest <!-- keep -->")
  })

  it("returns null for marker-only or empty bodies", () => {
    expect(stripEpicMarker("<!-- syrus-epic: #1 -->")).toBeNull()
    expect(stripEpicMarker(null)).toBeNull()
  })
})
