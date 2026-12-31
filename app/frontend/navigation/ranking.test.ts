import { describe, expect, it } from "vitest"
import { excerptWindow, rankTargets, safeText, scoreTarget, usageScore, TIER } from "./ranking"
import { mergeSources, mergeTarget, PER_SOURCE_LIMIT } from "./merge"
import type { Target } from "./types"

function target(id: string, title: string, extra: Partial<Target> = {}): Target {
  return { id: `page:${id}:x`, owner: "core.navigation", title, url: `/${id}`, category: "navigation", ...extra }
}

const titles = (rows: Target[]) => rows.map((row) => row.title)

describe("rankTargets tiers", () => {
  const job = target("job", "Fix login", { id: "slug:JOB:4812", slug: "JOB-4812", category: "jobs" })
  const epic = target("epic", "Epic 4812 plan", { id: "slug:EPIC:4812", slug: "EPIC-4812", category: "epics" })
  const queue = target("queue", "Landing queue", { breadcrumbs: ["Admin"], aliases: ["background jobs"] })

  it("puts exact canonical identifiers first, however they are typed", () => {
    for (const text of ["JOB-4812", "job4812", "job 4812", "Job-4812"]) {
      expect(titles(rankTargets([queue, epic, job], text))[0]).toBe("Fix login")
    }
  })

  it("matches bare digits against every accessible type without preferring one", () => {
    const first = rankTargets([epic, job], "4812").map((row) => row.id)
    expect(new Set(first)).toEqual(new Set([job.id, epic.id]))
    // Equal tier: the input order decides, so the answer is deterministic.
    expect(rankTargets([job, epic], "4812").map((row) => row.id)).toEqual([job.id, epic.id])
  })

  it("orders exact name, exact alias, breadcrumb, prefix, contains, abbreviation, fuzzy, then content-only", () => {
    const rows = [
      target("content", "Unrelated", { excerpt: "talks about queue internals", matchKind: "content" }),
      target("fuzzy", "Quarterly unified evaluation", { id: "page:fuzzy:x" }),
      target("contains", "Retry the queue"),
      target("prefix", "Queue health"),
      target("crumb", "Workers", { breadcrumbs: ["Queue"] }),
      target("alias", "Background work", { aliases: ["queue"] }),
      target("exact", "Queue")
    ]
    expect(titles(rankTargets(rows, "queue"))).toEqual([
      "Queue",
      "Background work",
      "Workers",
      "Queue health",
      "Retry the queue",
      "Quarterly unified evaluation",
      "Unrelated"
    ])
  })

  it("matches fuzzy abbreviations and accent-insensitive localized names", () => {
    expect(titles(rankTargets([queue, target("x", "Dashboard")], "lq"))).toEqual(["Landing queue"])
    expect(titles(rankTargets([queue, target("x", "Dashboard")], "ldq"))).toEqual(["Landing queue"])
    expect(titles(rankTargets([target("u", "Übersicht")], "ubersicht"))).toEqual(["Übersicht"])
    expect(titles(rankTargets([queue], "background"))).toEqual(["Landing queue"])
  })

  it("lets a qualified path beat the more popular unqualified folder", () => {
    const jobs = target("jobs-blocked", "Blocked", { breadcrumbs: ["Dashboard", "Jobs"], id: "folder:jobs:global:builtin:blocked" })
    const docs = target("docs-blocked", "Blocked", { breadcrumbs: ["Design Docs"], id: "folder:docs:global:builtin:blocked" })
    const popular = (row: Target) => (row === jobs ? 100 : 0)
    expect(rankTargets([jobs, docs], "docs blocked", undefined, { personal: popular })[0]).toBe(docs)
    expect(rankTargets([jobs, docs], "jobs blocked", undefined, { personal: popular })[0]).toBe(jobs)
    // Without a qualifier habits decide among equals, in either direction.
    expect(rankTargets([docs, jobs], "blocked", undefined, { personal: popular })[0]).toBe(jobs)
    expect(rankTargets([jobs, docs], "blocked", undefined, { personal: (row) => (row === docs ? 90 : 0) })[0]).toBe(docs)
  })

  it("never lets personalization lift a weaker tier over a stronger one", () => {
    const strong = target("a", "Queue")
    const weak = target("b", "Background", { aliases: ["queue maintenance"] })
    expect(rankTargets([weak, strong], "queue", undefined, { personal: (row) => (row === weak ? 1e9 : 0) })[0]).toBe(strong)
  })

  it("prefers the current repository among equals without excluding others", () => {
    const here = target("a", "Settings", { id: "entity:repo:1", repositoryId: 1 })
    const there = target("b", "Settings", { id: "entity:repo:2", repositoryId: 2 })
    expect(rankTargets([there, here], "settings", { repositoryId: 1 }).map((row) => row.id)).toEqual([here.id, there.id])
    expect(rankTargets([here, there], "settings", { repositoryId: 2 }).map((row) => row.id)).toEqual([there.id, here.id])
    expect(rankTargets([there, here], "settings")).toHaveLength(2)
  })

  it("is deterministic and keeps provider-trusted rows that text cannot explain", () => {
    const a = target("a", "Zeta", { id: "entity:x:2" })
    const b = target("b", "Alpha", { id: "entity:x:1" })
    const trusted = new Set([a.id, b.id])
    expect(rankTargets([a, b], "nothing-here", undefined, { trusted }).map((row) => row.id)).toEqual([a.id, b.id])
    expect(rankTargets([a, b], "nothing-here")).toEqual([])
    expect(rankTargets([b, a], "x")).toEqual(rankTargets([b, a], "x"))
  })

  it("scores identifiers above everything else", () => {
    expect(scoreTarget(job, "job-4812")).toBe(TIER.identifier)
  })
})

describe("safe text", () => {
  it("strips control and bidi override characters and collapses whitespace", () => {
    expect(safeText("a‮b\u0000  c\n d")).toBe("ab c d")
  })

  it("windows a long excerpt around the first match", () => {
    const text = `${"x ".repeat(200)}needle ${"y ".repeat(200)}`
    const out = excerptWindow(text, "needle", 60)
    expect(out).toContain("needle")
    expect(out.length).toBeLessThanOrEqual(64)
    expect(out.startsWith("…")).toBe(true)
  })
})

describe("mergeSources", () => {
  const base = target("job", "Fix login", { id: "entity:job:12", url: "/jobs/12", category: "jobs" })

  it("collapses one canonical id into one row keeping the best match, excerpt and anchor", () => {
    const title = { ...base, matchKind: "prefix" as const }
    const content = { ...base, matchKind: "content" as const, excerpt: "the phrase", deepLink: "/jobs/12#m5" }
    const merged = mergeSources([[title], [content]])
    expect(merged).toHaveLength(1)
    expect(merged[0]).toMatchObject({ matchKind: "prefix", excerpt: "the phrase", deepLink: "/jobs/12#m5", url: "/jobs/12" })
    expect(mergeSources([[content], [title]])[0]).toMatchObject({ matchKind: "prefix", excerpt: "the phrase" })
  })

  it("never adopts an anchor that points into another page", () => {
    const merged = mergeTarget({ ...base, matchKind: "exact" }, { ...base, matchKind: "content", deepLink: "/chats/9#m1" })
    expect(merged.deepLink).toBeUndefined()
  })

  it("keeps same-named folders with different identities apart and bounds each source", () => {
    const a = target("a", "Blocked", { id: "folder:jobs:global:builtin:blocked" })
    const b = target("b", "Blocked", { id: "folder:docs:global:builtin:blocked" })
    expect(mergeSources([[a], [b]])).toHaveLength(2)
    const many = Array.from({ length: PER_SOURCE_LIMIT + 10 }, (_, i) => target(`n${i}`, `N${i}`, { id: `entity:n:${i}` }))
    expect(mergeSources([many])).toHaveLength(PER_SOURCE_LIMIT)
  })
})

describe("personalized ties", () => {
  const jobs = target("work", "Blocked", { parentId: "work", breadcrumbs: ["Jobs"] })
  const docs = target("design", "Blocked", { parentId: "design", breadcrumbs: ["Design Docs"] })
  const frequent = { frequency: 0.9, picks: 0, recency: 1 }

  it("uses parent habits for new folders, yields to direct visits, and protects qualifiers and exact identifiers", () => {
    const usage = { work: frequent }
    const learned = { ...usage, [docs.id]: frequent }
    const favorites = new Set([jobs.id])
    const options = { personal: usageScore(learned, favorites) }
    expect(rankTargets([docs, jobs], "blocked", undefined, { personal: usageScore({}, new Set()) })[0]).toBe(docs)
    expect(rankTargets([docs, jobs], "blocked", undefined, { personal: usageScore(usage, new Set()) })[0]).toBe(jobs)
    expect(rankTargets([jobs, docs], "blocked", undefined, { personal: usageScore(learned, new Set()) })[0]).toBe(docs)
    expect(rankTargets([docs, jobs], "blocked", undefined, options)[0]).toBe(jobs)
    expect(rankTargets([jobs, docs], "docs blocked", undefined, options)[0]).toBe(docs)
    const exact = target("record", "Other", { id: "slug:DOC:12", slug: "DOC-12" })
    expect(rankTargets([{ ...jobs, title: "DOC-12", slug: "DOC-12" }, exact], "doc-12", undefined, options)[0]).toBe(exact)
    expect(rankTargets([jobs, docs], "unrelated", undefined, options)).toEqual([])
  })

  it("distinguishes picks from passive visits and prefers recent visits among equally frequent peers", () => {
    const usage = { [jobs.id]: frequent, [docs.id]: { ...frequent, recency: 0 } }
    const options = { personal: usageScore(usage, new Set()) }
    expect(rankTargets([docs, jobs], "blocked", undefined, options)[0]).toBe(jobs)
    usage[docs.id].picks = 0.5
    expect(rankTargets([jobs, docs], "blocked", undefined, options)[0]).toBe(docs)
  })
})
