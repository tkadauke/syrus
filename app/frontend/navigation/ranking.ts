import type { Context, Target } from "./types"

export type Rank = (targets: readonly Target[], query: string, context: Context) => Target[]

function normalize(value: string | undefined) {
  return (value ?? "").toLocaleLowerCase()
}

function slugKey(value: string | undefined) {
  return normalize(value).replace(/[\s-]/g, "")
}

/** Score one target for a non-empty query. 0 means "does not match". */
export function scoreTarget(target: Target, rawQuery: string): number {
  const query = normalize(rawQuery.trim())
  if (!query) return 0
  const title = normalize(target.title)
  const slug = slugKey(target.slug)
  const compact = query.replace(/[\s-]/g, "")
  const words = query.split(/\s+/).filter(Boolean)
  const where = normalize([...(target.breadcrumbs ?? []), target.subtitle, target.repository].filter(Boolean).join(" "))
  const both = `${where} ${title}`
  const aliases = normalize((target.aliases ?? []).join(" "))
  const detail = normalize([target.description, target.excerpt].filter(Boolean).join(" "))

  let score = 0
  if (slug && (slug === compact || slug.replace(/^\D+/, "") === compact)) score = 1000
  else if (title === query) score = 900
  else if (words.length > 1 && words.every((word) => both.includes(word)) && words.some((word) => title.includes(word))) score = 840
  else if (title.startsWith(query)) score = 800
  else if (title.includes(query) || (slug && slug.startsWith(compact))) score = 700
  else if (aliases.split(/\s+/).some((alias) => alias.startsWith(query))) score = 650
  else if (words.every((word) => `${both} ${aliases} ${detail}`.includes(word))) score = target.slug ? 300 : 600
  else if (query.length >= 3 && !query.includes(" ")) {
    let matched = 0
    for (const char of title) if (char === query[matched]) matched += 1
    if (matched === query.length) score = 400
  }
  return score
}

/** Default local ranking: filters non-matching targets and sorts best first. Stable for ties. */
export const defaultRank = (targets: readonly Target[], query: string, _context?: Context): Target[] => {
  if (!query.trim()) return [...targets]
  return targets
    .map((target, index) => ({ target, index, score: scoreTarget(target, query) }))
    .filter(({ score }) => score > 0)
    .sort((a, b) => b.score - a.score || a.index - b.index)
    .map(({ target }) => target)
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
