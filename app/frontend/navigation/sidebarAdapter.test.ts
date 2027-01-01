import { describe, expect, it } from "vitest"
import { defaultRank, highlightParts, scoreTarget } from "./ranking"
import { adminDefinitions, sidebarDefinitions, sidebarTargets } from "./sidebarAdapter"

const translate = (key: string, options?: { defaultValue?: string }) => options?.defaultValue ?? key

describe("sidebarTargets", () => {
  it("turns hidden and visible sidebar definitions into canonical navigation targets", () => {
    const definitions = sidebarDefinitions(
      [
        { id: "dashboard", label: "Dashboard", to: "/dashboard/jobs" },
        { id: "plugin.page", label: "Monitors", to: "/monitors" }
      ],
      [],
      "Workspace"
    )
    const targets = sidebarTargets(definitions, translate)
    expect(targets.map((target) => target.url)).toEqual(["/dashboard", "/monitors"])
    for (const target of targets) {
      expect(target.category).toBe("navigation")
      expect(target.id).toMatch(/^page:[\w.-]+:sidebar$/)
      expect(target.breadcrumbs).toEqual(["Workspace"])
    }
  })

  it("drops unsafe paths and duplicate destinations", () => {
    const targets = sidebarTargets(
      sidebarDefinitions(
        [
          { id: "a", label: "A", to: "/same" },
          { id: "b", label: "B", to: "/same" },
          { id: "c", label: "C", to: "//evil.example" },
          { id: "d", label: "D", to: "/api/v1/secret" }
        ],
        [],
        "Workspace"
      ),
      translate
    )
    expect(targets.map((target) => target.title)).toEqual(["A"])
  })

  it("keeps admin and sidebar scopes distinct and adds nested page children", () => {
    const targets = sidebarTargets(
      [
        ...sidebarDefinitions([{ id: "settings", label: "Settings", to: "/settings" }], [], "Workspace"),
        ...adminDefinitions([{ id: "settings", label: "Settings", to: "/admin/settings", groupLabel: "System" }], [], "Admin")
      ],
      translate
    )
    expect(new Set(targets.map((target) => target.id)).size).toBe(2)
    expect(targets[1].breadcrumbs).toEqual(["Admin", "System"])

    const nested = sidebarTargets(
      [
        {
          id: "docs",
          scope: "sidebar",
          label: "Docs",
          path: "/docs",
          navigation: { aliasKeys: ["alias.key"], children: [{ id: "drafts", labelKey: "nav.drafts", path: "/docs/drafts", order: 1 }] }
        }
      ],
      (key, options) => (key === "alias.key" ? "manual" : (options?.defaultValue ?? key))
    )
    expect(nested.map((target) => target.url)).toEqual(["/docs", "/docs/drafts"])
    expect(nested[0].aliases).toEqual(["manual"])
  })
})

describe("ranking", () => {
  const targets = sidebarTargets(
    sidebarDefinitions(
      [
        { id: "queue", label: "Landing queue", to: "/admin/queue" },
        { id: "jobs", label: "Jobs", to: "/jobs" }
      ],
      [],
      "Workspace"
    ),
    translate
  )

  it("filters non-matches and orders exact before partial matches", () => {
    expect(defaultRank(targets, "jobs").map((target) => target.title)).toEqual(["Jobs"])
    expect(defaultRank(targets, "zzz")).toEqual([])
    expect(defaultRank(targets, "")).toHaveLength(2)
  })

  it("matches a slug with or without its prefix", () => {
    const row = { ...targets[0], id: "slug:JOB:4812", url: "/jobs/4812", slug: "JOB-4812", title: "Fix starvation" }
    expect(scoreTarget(row, "job 4812")).toBe(1000)
    expect(scoreTarget(row, "4812")).toBe(1000)
  })

  it("splits highlight parts around the first match", () => {
    expect(highlightParts("Landing queue", "queue")).toEqual([
      { text: "Landing ", match: false },
      { text: "queue", match: true }
    ])
    expect(highlightParts("Landing", "")).toEqual([{ text: "Landing", match: false }])
  })
})
