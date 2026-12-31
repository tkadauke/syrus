import type { Target } from "./types"

// Local matching for the Go to… dialog. Pure so rankers, tests and plugins can
// reuse it; scores mirror the interaction reference: slug, exact title, prefix,
// substring, every-word, then a conservative subsequence match.

function normalize(value: string | undefined) {
  return (value ?? "").toLowerCase().normalize("NFKD").replace(/\p{M}/gu, "")
}

function compact(value: string) {
  return value.replace(/[\s-]+/g, "")
}

export function scoreTarget(target: Target, rawQuery: string): number {
  const query = normalize(rawQuery).trim()
  if (!query) return 0
  const title = normalize(target.title)
  const slug = normalize(target.slug)
  const crumbs = normalize((target.breadcrumbs ?? []).join(" "))
  const aliases = normalize((target.aliases ?? []).join(" "))
  const detail = normalize([target.subtitle, target.description, target.excerpt].filter(Boolean).join(" "))
  const words = query.split(/\s+/).filter(Boolean)
  const joined = compact(query)
  const both = `${crumbs} ${title}`
  let score = 0
  if (slug && (compact(slug) === joined || slug.replace(/^\D+-?/, "") === joined)) score = 1000
  else if (title === query) score = 900
  else if (words.length > 1 && words.every((word) => both.includes(word)) && words.some((word) => title.includes(word))) score = 840
  else if (title.startsWith(query)) score = 800
  else if (title.includes(query) || (slug && compact(slug).startsWith(joined))) score = 700
  else if (words.every((word) => `${both} ${aliases} ${detail}`.includes(word))) score = slug ? 300 : 600
  if (!score && query.length >= 3 && !/\s/.test(query)) {
    let index = 0
    for (const char of title) if (char === query[index]) index += 1
    if (index === query.length) score = 400
  }
  return score
}

export type Scored<T extends Target = Target> = { target: T; score: number }

export function matchTargets<T extends Target>(targets: readonly T[], query: string): Array<Scored<T>> {
  return targets
    .map((target, position) => ({ target, score: scoreTarget(target, query), position }))
    .filter((entry) => entry.score > 0)
    .sort((a, b) => b.score - a.score || a.position - b.position)
    .map(({ target, score }) => ({ target, score }))
}

// Splits text around the first case-insensitive occurrence of `query` so the
// caller can render the match without injecting HTML.
export function highlightParts(text: string, query: string): Array<{ text: string; match: boolean }> {
  const needle = query.trim()
  if (!needle) return [{ text, match: false }]
  const at = text.toLowerCase().indexOf(needle.toLowerCase())
  if (at < 0) return [{ text, match: false }]
  return [
    { text: text.slice(0, at), match: false },
    { text: text.slice(at, at + needle.length), match: true },
    { text: text.slice(at + needle.length), match: false }
  ].filter((part) => part.text)
}
