import type { Target } from "./types"

/** Bounds: one source can never crowd out the rest, and the list stays scannable. */
export const PER_SOURCE_LIMIT = 20
export const TOTAL_LIMIT = 50

const KIND_STRENGTH = { exact: 4, prefix: 3, fuzzy: 2, content: 1 } as const

function strength(target: Target) {
  return target.matchKind ? KIND_STRENGTH[target.matchKind] : 0
}

/**
 * Two discoveries of the same canonical identity. The stronger match supplies the display; the
 * destination url, title and metadata stay those the owner resolved. An excerpt or anchor from the
 * weaker copy is kept when the stronger one has none, but only when it points into the same page.
 */
export function mergeTarget(current: Target, incoming: Target): Target {
  const [best, other] = strength(incoming) > strength(current) ? [incoming, current] : [current, incoming]
  const merged: Target = { ...other, ...best }
  merged.url = best.url
  merged.excerpt = best.excerpt ?? other.excerpt
  const anchor = best.deepLink ?? (other.deepLink?.startsWith(best.url) ? other.deepLink : undefined)
  if (anchor) merged.deepLink = anchor
  else delete merged.deepLink
  merged.aliases = [...new Set([...(best.aliases ?? []), ...(other.aliases ?? [])])]
  if (!merged.aliases.length) delete merged.aliases
  return merged
}

/** Merges by canonical id, keeping first-seen order so earlier (local, faster) sources stay stable. */
export function mergeSources(sources: ReadonlyArray<readonly Target[]>, perSource = PER_SOURCE_LIMIT): Target[] {
  const byId = new Map<string, Target>()
  for (const source of sources) {
    for (const target of source.slice(0, perSource)) {
      const key = target.id || target.url
      const existing = byId.get(key)
      byId.set(key, existing ? mergeTarget(existing, target) : target)
    }
  }
  return [...byId.values()]
}
