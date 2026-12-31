import type { Usage } from "./client"
import type { Context, Manifest, Target } from "./types"

/** Ids of rows a provider returned for this query, so they stay even when local text matching cannot explain them. */
export type TrustedIds = ReadonlySet<string>
export type Rank = (targets: readonly Target[], query: string, context?: Context, trusted?: TrustedIds) => Target[]
/** Per-user scoring hook (favorites, previous selections, visit history). Bounded to 0..100 by the ranker. */
export type PersonalScore = (target: Target, query: string) => number

// The maximum learned bonus is 39. Manual favorites win a tie even
// against a saturated destination, without changing the match tier.
export function usageScore(usage: Usage | undefined, favorites: ReadonlySet<string>, page?: string, manifest?: Manifest | null) {
  const current = page && manifest?.providers.find((source) => source.pageIds)?.pageIds?.[page]
  return (target: Target) => {
    const direct = usage?.[target.id]
    const parent = target.parentId && usage?.[target.parentId]
    return (
      (favorites.has(target.id) ? 60 : 0) +
      (direct ? 18 * direct.picks + 12 * direct.frequency + 3 * direct.recency : 0) +
      (parent ? 5 * parent.frequency : 0) +
      (current && target.parentId === current ? 1 : 0)
    )
  }
}

// DOC-53 ranking tiers, strongest first. Personalization only reorders rows inside a tier.
export const TIER = {
  identifier: 1000,
  qualified: 950,
  exactName: 900,
  exactAlias: 880,
  breadcrumb: 860,
  prefix: 800,
  wordPrefix: 760,
  aliasPrefix: 740,
  slugPrefix: 720,
  contains: 700,
  initials: 500,
  fuzzy: 400,
  detail: 300,
  content: 200,
  trusted: 150
} as const

const KIND_TIER = { exact: TIER.exactName, prefix: TIER.prefix, fuzzy: TIER.fuzzy, content: TIER.content } as const

/** Case-insensitive, accent-insensitive text so "Übersicht" is found by "ubersicht". */
export function fold(value: string | undefined) {
  return (value ?? "")
    .normalize("NFD")
    .replace(/\p{M}+/gu, "")
    .toLocaleLowerCase()
}

function slugKey(value: string | undefined) {
  return fold(value).replace(/[\s-]/g, "")
}

function initialsOf(text: string) {
  return text
    .split(/[\s\-_/·›>]+/)
    .filter(Boolean)
    .map((word) => word[0])
    .join("")
}

function subsequence(text: string, query: string) {
  let matched = 0
  for (const char of text) if (char === query[matched]) matched += 1
  return matched === query.length
}

/** Score one target for a non-empty query. 0 means "does not match". */
export function scoreTarget(target: Target, rawQuery: string): number {
  const query = fold(rawQuery.trim()).replace(/\s+/g, " ")
  if (!query) return 0
  const title = fold(target.title)
  const slug = slugKey(target.slug)
  const compact = query.replace(/[\s-]/g, "")
  const words = query.split(" ").filter(Boolean)
  const crumbs = (target.breadcrumbs ?? []).map(fold)
  const where = fold([target.subtitle, target.repository].filter(Boolean).join(" "))
  const path = [...crumbs, where, title].filter(Boolean).join(" ")
  const aliasList = (target.aliases ?? []).map(fold)
  const detail = fold([target.description, target.excerpt].filter(Boolean).join(" "))

  if (slug && (slug === compact || slug.replace(/^\D+/, "") === compact)) {
    // A child view can display its parent's slug, but the record itself owns the identifier.
    return target.id.startsWith("page:") ? TIER.identifier - 1 : TIER.identifier
  }
  // Explicit qualifiers ("docs blocked") must be satisfied by the whole path, with at least one
  // word coming from the parents and one from the name, so the qualified folder wins.
  if (words.length > 1) {
    const inCrumbs = (word: string) => crumbs.some((crumb) => crumb.includes(word)) || where.includes(word)
    if (words.every((word) => path.includes(word)) && words.some(inCrumbs) && words.some((word) => title.includes(word))) {
      return TIER.qualified + Math.min(words.filter(inCrumbs).length, 9)
    }
  }
  if (title === query) return TIER.exactName
  if (aliasList.includes(query)) return TIER.exactAlias
  if (crumbs.includes(query)) return TIER.breadcrumb
  if (title.startsWith(query)) return TIER.prefix + Math.round((9 * query.length) / title.length)
  if (words.length > 1 && words.every((word) => title.split(/\s+/).some((part) => part.startsWith(word)))) return TIER.wordPrefix
  if (title.split(/[\s\-_/]+/).some((part) => part.startsWith(query))) return TIER.wordPrefix
  if (aliasList.some((alias) => alias.startsWith(query) || alias.split(/\s+/).some((part) => part.startsWith(query)))) return TIER.aliasPrefix
  if (slug && slug.startsWith(compact)) return TIER.slugPrefix
  if (title.includes(query) || (words.length > 1 && words.every((word) => title.includes(word)))) return TIER.contains
  if (words.every((word) => path.includes(word))) return TIER.breadcrumb - 40
  if (!query.includes(" ") && query.length >= 2) {
    // Abbreviations: "lq" → Landing queue, "bg" → Background jobs.
    if (initialsOf(title).startsWith(query) || aliasList.some((alias) => initialsOf(alias).startsWith(query))) return TIER.initials
    if (query.length >= 3 && (subsequence(title, query) || aliasList.some((alias) => subsequence(alias, query)))) return TIER.fuzzy
  }
  if (words.every((word) => `${path} ${aliasList.join(" ")} ${detail}`.includes(word))) return target.slug ? TIER.detail : TIER.detail + 20
  return 0
}

function tierOf(target: Target, query: string, trusted?: TrustedIds) {
  const text = scoreTarget(target, query)
  const kind = target.matchKind ? KIND_TIER[target.matchKind] : 0
  // A provider that matched on content says nothing about names: do not let it outrank a real name hit.
  const tier = Math.max(text, kind)
  return tier || (trusted?.has(target.id) ? TIER.trusted : 0)
}

export type RankOptions = {
  /** Per-user hook; its result is clamped to 0..100 and only orders rows inside one tier. */
  personal?: PersonalScore
  /** Original order of equally good rows; defaults to the input order (navigation order, then provider order). */
  trusted?: TrustedIds
}

/**
 * Deterministic ranking: tier, then per-user score, then current repository, then input order,
 * then stable identity. Non-matching rows are dropped. Never prefers one entity type over another.
 */
export function rankTargets(targets: readonly Target[], query: string, context?: Pick<Context, "repositoryId">, options: RankOptions = {}): Target[] {
  if (!query.trim()) return [...targets]
  const personal = options.personal
  return targets
    .map((target, index) => {
      const tier = tierOf(target, query, options.trusted)
      const bonus = personal ? Math.max(0, Math.min(100, Number(personal(target, query)) || 0)) : 0
      const here = context?.repositoryId !== undefined && target.repositoryId === context.repositoryId ? 1 : 0
      return { target, index, tier, bonus, here }
    })
    .filter(({ tier }) => tier > 0)
    .sort(
      (a, b) =>
        b.tier - a.tier || b.bonus - a.bonus || b.here - a.here || a.index - b.index || (a.target.id < b.target.id ? -1 : a.target.id > b.target.id ? 1 : 0)
    )
    .map(({ target }) => target)
}

/** Default ranking used when no extension supplies one. */
export const defaultRank: Rank = (targets, query, context, trusted) => rankTargets(targets, query, context, { trusted })

const CONTROLS = /[\u0000-\u0008\u000b-\u001f\u007f-\u009f​-‏‪-‮⁦-⁩﻿]/g

/** Plain text only: the UI renders it through React text nodes, and this removes control and bidi-override characters too. */
export function safeText(text: string | undefined) {
  return (text ?? "").replace(CONTROLS, "").replace(/\s+/g, " ").trim()
}

/** A short window of an excerpt around the first match, so a long message shows the relevant part. */
export function excerptWindow(text: string, query: string, max = 140) {
  const clean = safeText(text)
  if (clean.length <= max) return clean
  const needle = fold(query.trim())
  const at = needle ? fold(clean).indexOf(needle) : -1
  const start = Math.max(0, Math.min(at < 0 ? 0 : at - Math.floor((max - needle.length) / 3), clean.length - max))
  return `${start > 0 ? "…" : ""}${clean.slice(start, start + max).trim()}${start + max < clean.length ? "…" : ""}`
}

/** Splits text around the first case-insensitive occurrence of query, for <mark> rendering. */
export function highlightParts(text: string, query: string): Array<{ text: string; match: boolean }> {
  const needle = query.trim().toLocaleLowerCase()
  const index = needle ? text.toLocaleLowerCase().indexOf(needle) : -1
  if (index < 0) return [{ text, match: false }]
  return [
    { text: text.slice(0, index), match: false },
    { text: text.slice(index, index + needle.length), match: true },
    { text: text.slice(index + needle.length), match: false }
  ].filter((part) => part.text)
}
