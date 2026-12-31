import { useEffect, useMemo, useState } from "react"
import { subscribeToPluginContributions } from "../../pluginContributionRegistry"
import { mergeSources } from "../../navigation/merge"
import type { NavigationClient } from "../../navigation/client"
import type { AdvancedLink, Batch, Category, Descriptor, Manifest, Target } from "../../navigation/types"

export const REMOTE_LIMIT = 20
export const SEARCH_DEBOUNCE_MS = 150

export type LiveStatus = {
  /** A provider this query reaches has not answered yet (including the debounce wait). */
  loading: boolean
  /** Providers that timed out or errored for this query. Their rows, if any, are partial. */
  failed: number
  /** Providers this query reaches. */
  expected: number
  /** The query looks like a slug or number a provider can resolve, so it was dispatched without waiting. */
  identifier: boolean
}

type State = { key: string; batches: Record<string, Batch>; done: boolean }

// Slugs may use a space, a hyphen or no separator. Providers decide which slugs and bare numbers they resolve.
const IDENTIFIER_SHAPE = /^(?:[a-z][a-z0-9]*[\s-]?\d+|\d+)$/i

export type LiveSearchInput = {
  client: NavigationClient | null | undefined
  manifest: Manifest | null | undefined
  query: string
  category: Category
  repositoryId?: number
  page?: string
}

/**
 * A provider can resolve this identifier-shaped query when it declares a pattern that matched, or when
 * it owns the slug prefix ("INC" in "INC-12") even though it declares no pattern.
 */
export function claimsIdentifier(entry: Descriptor, query: string) {
  if (!IDENTIFIER_SHAPE.test(query)) return false
  if (entry.pattern !== undefined) return true
  const prefix = /^[a-z][a-z0-9]*?(?=[\s-]?\d+$)/i.exec(query)?.[0]?.toUpperCase()
  return Boolean(prefix) && entry.owns.some((owned) => owned.startsWith("slug:") && owned.slice(5).toUpperCase() === prefix)
}

const isLocal = (entry: Descriptor) => Boolean(entry.local)
const isRemote = (entry: Descriptor) => !entry.local

/**
 * Coordinates provider queries for the dialog. Local providers are asked on every keystroke, remote
 * ones after a short pause (slugs and numbers immediately). Each provider's answer is published as
 * it arrives and discarded unless it still belongs to the exact query, tab, scope, repository and
 * provider set that asked, so a late page can never replace or be opened for a newer search.
 */
export function useLiveSearch({ client, manifest, query, category, repositoryId, page }: LiveSearchInput) {
  const [generation, setGeneration] = useState(0)
  const [rejections, setRejections] = useState(0)
  const [state, setState] = useState<State>({ key: "", batches: {}, done: false })
  const scope = manifest?.scope ?? ""
  const providerIds = (manifest?.providers ?? []).map((entry) => entry.id).join(",")

  // A plugin being enabled or disabled changes who may answer; start over instead of mixing sets.
  useEffect(() => {
    const off = subscribeToPluginContributions(({ kind }) => {
      if (kind === "navigation_provider") setGeneration((value) => value + 1)
    })
    // Returning from another device or window can change per-record access
    // without changing the manifest. Discard old hits alongside favorites.
    const refresh = () => setGeneration((value) => value + 1)
    window.addEventListener("focus", refresh)
    return () => {
      window.removeEventListener("focus", refresh)
      off()
    }
  }, [])

  // A rejected scope makes everything already received untrustworthy: discard it at once, not after the refresh.
  useEffect(() => client?.onRejected(() => setRejections((value) => value + 1)), [client])

  const key = JSON.stringify([query, category, scope, providerIds, repositoryId ?? null, page ?? null, generation, rejections])
  const expected = useMemo(() => client?.eligible(query, category) ?? [], [client, manifest, query, category, providerIds, scope, generation, rejections])
  const identifier = expected.some((entry) => claimsIdentifier(entry, query))

  useEffect(() => {
    if (!client) return
    const controller = new AbortController()
    const local = client.eligible(query, category, isLocal)
    const remote = client.eligible(query, category, isRemote)
    let outstanding = (local.length ? 1 : 0) + (remote.length ? 1 : 0)
    setState({ key, batches: {}, done: outstanding === 0 })
    if (outstanding === 0) return
    const publish = (batch: Batch) => {
      if (controller.signal.aborted) return
      setState((current) => (current.key === key ? { ...current, batches: { ...current.batches, [batch.source]: batch } } : current))
    }
    const finish = () => {
      outstanding -= 1
      if (outstanding === 0 && !controller.signal.aborted) setState((current) => (current.key === key ? { ...current, done: true } : current))
    }
    const context = { category, repositoryId, page, limit: REMOTE_LIMIT, signal: controller.signal }
    const run = (filter: (entry: Descriptor) => boolean) =>
      client
        .search(query, context, publish, filter)
        .catch(() => {
          // handled-error-expected: the client reports provider failures itself and publishes them as failed batches.
          return []
        })
        .then(finish)

    if (local.length) void run(isLocal)
    let timer: number | undefined
    if (remote.length) {
      const immediate = !query || remote.some((entry) => claimsIdentifier(entry, query))
      if (immediate) void run(isRemote)
      else timer = window.setTimeout(() => void run(isRemote), SEARCH_DEBOUNCE_MS)
    }
    return () => {
      controller.abort()
      window.clearTimeout(timer)
    }
  }, [client, manifest, key, query, category, repositoryId, page])

  return useMemo(() => {
    const current = state.key === key
    const order = new Map(expected.map((entry, index) => [entry.id, index]))
    const batches = current
      ? Object.values(state.batches).sort((a, b) => (order.get(a.source) ?? 0) - (order.get(b.source) ?? 0) || a.source.localeCompare(b.source))
      : []
    const rows: Target[] = mergeSources(batches.map((batch) => batch.targets))
    const advanced: (AdvancedLink & { source: string }) | undefined = batches.flatMap((batch) =>
      batch.advanced ? [{ ...batch.advanced, source: batch.source }] : []
    )[0]
    const status: LiveStatus = {
      loading: expected.length > 0 && !(current && state.done),
      failed: batches.filter((batch) => batch.failed).length,
      expected: expected.length,
      identifier
    }
    return { rows, trusted: new Set(rows.map((row) => row.id)) as ReadonlySet<string>, advanced, status, key }
  }, [expected, identifier, key, state])
}
