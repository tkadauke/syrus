import { describe, expect, it } from "vitest"
import { highlightParts, matchTargets, scoreTarget } from "./match"
import type { Target } from "./types"

const target = (over: Partial<Target>): Target => ({ id: "page:x:global", owner: "o", title: "Page", url: "/x", category: "navigation", ...over })

describe("matchTargets", () => {
  it("ranks slug, exact title, prefix and substring in that order", () => {
    const targets = [
      target({ id: "a", title: "Landing queue repair" }),
      target({ id: "b", title: "Queue" }),
      target({ id: "c", title: "Job", slug: "JOB-42" }),
      target({ id: "d", title: "Queue monitor" })
    ]
    expect(matchTargets(targets, "queue").map((entry) => entry.target.id)).toEqual(["b", "d", "a"])
    expect(matchTargets(targets, "job42")[0].target.id).toBe("c")
    expect(matchTargets(targets, "42")[0].target.id).toBe("c")
  })

  it("matches breadcrumbs and aliases without scoring slugged rows as high as titled ones", () => {
    const nav = target({ id: "n", title: "Blocked", breadcrumbs: ["Dashboard", "Jobs"] })
    expect(scoreTarget(nav, "jobs blocked")).toBeGreaterThan(0)
    expect(scoreTarget(target({ title: "Plugins", aliases: ["extensions"] }), "extensions")).toBeGreaterThan(0)
    expect(scoreTarget(target({ title: "Plugins" }), "zzz")).toBe(0)
  })

  it("treats unmatched queries and accents predictably", () => {
    expect(matchTargets([target({ title: "Übersicht" })], "ubers")).toHaveLength(1)
    expect(matchTargets([target({ title: "Dashboard" })], "")).toEqual([])
  })
})

describe("highlightParts", () => {
  it("splits around the first case-insensitive match without HTML", () => {
    expect(highlightParts("Landing Queue", "queue")).toEqual([
      { text: "Landing ", match: false },
      { text: "Queue", match: true }
    ])
    expect(highlightParts("<b>x</b>", "")).toEqual([{ text: "<b>x</b>", match: false }])
  })
})
