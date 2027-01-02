import { reportHandledError } from "../lib/handledErrorReporting"
import { ApiError, postJson } from "../api/client"
import { subscribeToPluginContributions } from "../pluginContributionRegistry"
import { safePath } from "./catalog"
import { localProvider } from "./local"
import type { AdvancedLink, Batch, Context, Descriptor, Manifest, Target } from "./types"

type Response = { targets: Target[]; failed: boolean; scope: string; advancedSearch?: AdvancedLink }
type Filter = (entry: Descriptor) => boolean
type Publish = (batch: Batch) => void

// Same fixed-width atoms and optional final repetition as Navigation::Catalog.
// Validate before constructing a RegExp on the main thread.
const queryPattern = /^\^?(?:[A-Za-z0-9_ .-]|\\[dws]|\[[A-Za-z0-9_ -]+\])+[+*]?\$?$/

function ownerFor(id: string, providers: Descriptor[]) {
  if (typeof id !== "string" || id.length > 400) return
  const parts = id.split(":")
  const lengths: Record<string, number> = { page: 3, folder: 5, repository: 2, slug: 3, entity: 3 }
  if (parts.length !== lengths[parts[0]] || parts.some((part) => !/^[\w.-]{1,80}$/.test(part))) return
  if (parts[0] === "folder" && !["personal", "builtin"].includes(parts[3])) return
  const namespace = parts[0] === "repository" ? "repository" : parts.slice(0, 2).join(":")
  const matches = providers.filter((entry) => entry.owns.includes(namespace))
  return matches.length === 1 ? matches[0] : undefined
}

function validAnchor(row: Target, owner: Descriptor, query?: string) {
  if (row.viewAll) {
    return (
      row.viewAll === true &&
      !!query &&
      row.url === owner.queryRoute &&
      !row.url.includes("?") &&
      row.deepLink === row.url + "?" + new URLSearchParams({ query }).toString()
    )
  }
  if (!row.deepLink) return true
  const separator = row.url.includes("?") ? "&" : "?"
  const prefix = row.url + (owner.anchorParam ? separator + owner.anchorParam + "=" : "#")
  return row.deepLink.startsWith(prefix) && /^[\w.-]{1,80}$/.test(row.deepLink.slice(prefix.length))
}

function authorizedRoute({ url, id }: Target, owner: Descriptor) {
  if (!safePath(url)) return false
  const [path, query] = url.split("?")
  if (owner.indexed && !owner.local && id.startsWith("entity:") && /^\/repositories\/[1-9]\d{0,18}\/plugin\/[\w.-]+$/.test(path)) {
    const selection = query?.match(/^[a-z][a-z0-9_]*_id=([1-9]\d{0,18})$/)
    if (selection && id.endsWith(":" + selection[1])) return true
  }
  return matchesRoute(path, query, owner.routes)
}

export function matchesRoute(path: string, query: string | undefined, routes: string[]) {
  const segments = path.split("/")
  return routes.some((template) => {
    if (typeof template !== "string" || template.length > 1024) return false
    const [route, literalQuery, extra] = template.split("?")
    const folder = literalQuery === "smart_folder_id=:folder_id" && /^smart_folder_id=[1-9]\d*$/.test(query ?? "")
    if (extra !== undefined || (literalQuery !== query && !folder)) return false
    const parts = route.split("/")
    return parts.length === segments.length && parts.every((part, index) => (part === ":id" ? segments[index] !== "" : part === segments[index]))
  })
}

// A registered slug's authorized record can determine both the query and
// the fragment. Only the server resolver can attest to that destination.
function validSlugPath(url: string) {
  if (typeof url !== "string" || url.length > 1024) return false
  const [path, fragment, extra] = url.split("#")
  const route = path.split("?")[0]
  return (
    safePath(path) &&
    route !== "/" &&
    !route.includes("//") &&
    !/^\/(?:app-shell\/)?(?:setup|repositories\/[^/]+\/memberships)\/?$/i.test(route) &&
    !/^\/(?:s(?:\/|$)|api$|(?:[A-Z][A-Z0-9_]*-\d+|workflows|epics|achievements|service-worker\.js|metrics|up|readyz|manifest\.json)\/?$)/.test(route) &&
    extra === undefined &&
    (fragment === undefined || /^[\w.-]{1,80}$/.test(fragment))
  )
}

function validAdvanced(link: unknown, owner: Descriptor): AdvancedLink | undefined {
  if (!link || typeof link !== "object") return
  const { url, title } = link as AdvancedLink
  if (typeof url !== "string" || url.length > 1024) return
  // The query string carries the user's search text, so unlike a destination it cannot be a fixed literal:
  // the path must be one of the provider's routes and the query limited to URL-encoded characters.
  const [path, query, extra] = url.split("?")
  if (extra !== undefined || !/^[\w=&.~%+-]{0,512}$/.test(query ?? "")) return
  if (
    !safePath(path) ||
    !matchesRoute(
      path,
      undefined,
      owner.routes.map((route) => route.split("?")[0])
    )
  )
    return
  return { url, title: typeof title === "string" && title.trim() && title.length <= 120 ? title : undefined }
}

// Slugs may use a space, a hyphen or no separator. Providers decide which slugs and bare numbers they resolve.
const IDENTIFIER_SHAPE = /^(?:[a-z][a-z0-9]*[\s-]?\d+|\d+)$/i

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

// Leave browser connections available for foreground visits and the destination itself.
// A provider's deadline starts only when a worker actually dispatches its request.
const MAX_REMOTE_SEARCHES = 3

// Match Navigation::Dispatch::MAX_SOURCES. Keep high-priority lookups
// independent so a slow title provider cannot hold up a page or slug.
const MAX_SOURCES = 5

async function searchProviders(entries: Descriptor[], query: string, active: () => boolean, dispatch: (group: Descriptor[]) => Promise<Batch[]>) {
  const batches: Batch[] = []
  const identifiers: number[] = []
  const navigation: number[] = []
  const records: number[] = []
  const run = async (indices: number[]) => {
    const results = await dispatch(indices.map((index) => entries[index]))
    indices.forEach((index, position) => {
      batches[index] = results[position]
    })
  }
  const tasks: Promise<void>[] = []
  entries.forEach((entry, index) => {
    if (entry.local) tasks.push(run([index]))
    else if (claimsIdentifier(entry, query)) identifiers.push(index)
    else if (entry.pageIds || entry.owns.some((key) => key.startsWith("folder:"))) navigation.push(index)
    else records.push(index)
  })
  const remote = [...identifiers, ...navigation].map((index) => [index])
  // Spread title lookups across workers while amortizing access checks.
  const size = Math.min(MAX_SOURCES, Math.ceil(records.length / MAX_REMOTE_SEARCHES))
  for (let i = 0; i < records.length; i += size) remote.push(records.slice(i, i + size))
  let next = 0
  const worker = async () => {
    while (active() && next < remote.length) await run(remote[next++])
  }
  for (let i = 0; i < Math.min(MAX_REMOTE_SEARCHES, remote.length); i++) tasks.push(worker())
  await Promise.all(tasks)
  return batches
}

/** Providers asked about this query, in manifest order. Shared by search and the dialog's loading state. */
function eligibleProviders(manifest: Manifest, query: string, category: Context["category"], filter?: Filter) {
  if (query.length > 256) return []
  return manifest.providers.filter((entry) => {
    if (entry.resolveOnly) return false
    if (filter && !filter(entry)) return false
    if (category !== "all" && !entry.categories.includes(category)) return false
    if (query.length < entry.minQueryLength) return false
    const pattern = entry.pattern
    if (pattern === undefined) return true
    try {
      return pattern.length <= 128 && queryPattern.test(pattern) && new RegExp(pattern).test(query)
    } catch (error) {
      reportHandledError(error, { surface: "navigation", operation: "provider", stage: "pattern", recoverability: "non_retryable" })
      return false
    }
  })
}

export function validTarget(row: Target, manifest: Manifest, context: Context, local?: Descriptor, query?: string) {
  if (!row || typeof row.title !== "string" || !row.title.trim()) return false
  if (Object.values(row).some((value) => typeof value === "function") || "action" in row || "method" in row) return false
  const parts = row.excerptParts
  if (
    parts !== undefined &&
    (!Array.isArray(parts) ||
      !parts.length ||
      parts.length > 64 ||
      !parts.every((part) => part && typeof part.text === "string" && part.text.length && typeof part.highlight === "boolean") ||
      parts.map((part) => part.text).join("") !== row.excerpt ||
      Array.from(row.excerpt).length > 320)
  )
    return false
  const owner = ownerFor(row.id, manifest.providers)
  return (
    owner &&
    (!local || owner === local) &&
    row.owner === owner.id &&
    (context.category === "all" || row.category === context.category) &&
    (row.category === "all" || owner.categories.includes(row.category)) &&
    (owner.id === "core.slugs" && !local ? validSlugPath(row.url) : authorizedRoute(row, owner)) &&
    validAnchor(row, owner, query)
  )
}

export type Favorite = Target & { position: number }
export type Usage = Record<string, { frequency: number; recency: number; picks: number }>
export type FavoriteList = { recents?: Target[]; usage?: Usage; shortcutsEnabled: boolean; targets: Favorite[]; revision: string; failed: boolean }
export type FavoriteChange =
  | { operation: "add"; id: string; owner: string }
  | { operation: "remove"; id: string; revision: string }
  | { operation: "order"; ids: string[]; revision: string }

export class NavigationClient {
  private rejected?: Manifest
  private rejectionListeners = new Set<() => void>()
  private pendingVisit?: Promise<void>
  private epoch = new AbortController()
  private unsubscribe = subscribeToPluginContributions(({ kind }) => {
    if (kind === "navigation_provider") this.invalidate()
  })

  constructor(
    private current: () => Manifest | null | undefined,
    private onStale: () => void
  ) {}

  /** True while the manifest in use was refused by the server and has not been replaced yet. */
  isRejected() {
    const manifest = this.current()
    return Boolean(manifest && manifest === this.rejected)
  }

  /** Called immediately when a provider answer proves the manifest scope is stale. */
  onRejected(listener: () => void) {
    this.rejectionListeners.add(listener)
    return () => void this.rejectionListeners.delete(listener)
  }

  invalidate() {
    this.pendingVisit = undefined
    this.epoch.abort()
    this.epoch = new AbortController()
  }

  dispose() {
    this.unsubscribe()
    this.epoch.abort()
  }

  /** Providers a search for this query would reach (patterns, minimum length and category applied). */
  eligible(query: string, category: Context["category"], filter?: Filter): Descriptor[] {
    const manifest = this.current()
    return manifest && manifest !== this.rejected ? eligibleProviders(manifest, query, category, filter) : []
  }

  /** `publish` receives each provider's batch as it settles; `filter` narrows which providers are asked. */
  search(query: string, context: Context, publish?: Publish, filter?: Filter) {
    return this.run({ query }, context, publish, filter)
  }

  resolve(ids: string[], context: Context, publish?: Publish) {
    return this.run({ ids }, context, publish)
  }

  private rejectScope(manifest: Manifest) {
    this.rejected = manifest
    this.invalidate()
    this.rejectionListeners.forEach((listener) => listener())
    this.onStale()
  }

  async visit(navigation_route: string, foreground: boolean, selected?: Target) {
    const manifest = this.current()
    if (!manifest || this.isRejected()) return
    const signal = this.epoch.signal
    const previous = this.pendingVisit
    const write = async () => {
      if (previous) await previous
      if (signal.aborted || this.current()?.scope !== manifest.scope || this.isRejected()) return
      try {
        await postJson(
          "/api/v1/app/navigation/visit",
          {
            scope: manifest.scope,
            navigation_route,
            foreground,
            ...(selected && { id: selected.id, owner: selected.owner })
          },
          signal
        )
      } catch (error) {
        if (signal.aborted || this.current()?.scope !== manifest.scope) return
        if (error instanceof ApiError && [401, 403, 409].includes(error.status)) this.rejectScope(manifest)
        else reportHandledError(error, { surface: "navigation", operation: "visit", stage: "request", recoverability: "retryable" })
      }
    }
    // Serialize within this client so slow provider resolution cannot
    // timestamp an earlier transition after a later one.
    const pending = (this.pendingVisit = write())
    try {
      await pending
    } finally {
      if (this.pendingVisit === pending) this.pendingVisit = undefined
    }
  }

  async favorites(cancel: AbortSignal, change?: FavoriteChange, favoritesOnly = false): Promise<FavoriteList | undefined> {
    const manifest = this.current()
    if (!manifest || this.isRejected()) return
    const signal = AbortSignal.any([cancel, this.epoch.signal])
    const active = () => !signal.aborted && manifest.scope === this.current()?.scope
    while (!favoritesOnly && this.pendingVisit && active()) await this.pendingVisit
    if (!active() || this.isRejected()) return
    const path = "/api/v1/app/navigation/favorites" + (change ? "/" + change.operation : "")
    try {
      const result = await postJson<FavoriteList & { scope: string }>(
        path,
        { scope: manifest.scope, ...change, ...(favoritesOnly && { favoritesOnly }) },
        signal
      )
      if (!active()) return
      if (result.scope !== manifest.scope) {
        this.rejectScope(manifest)
        return
      }
      const context = { category: "all" as const, limit: result.targets.length, signal }
      const targets = result.targets.filter((row) => validTarget(row, manifest, context) && Number.isInteger(row.position) && row.position > 0)
      const unique = new Set(targets.map((row) => row.position)).size === targets.length && new Set(targets.map((row) => row.id)).size === targets.length
      return {
        targets,
        recents: result.recents?.filter((row) => validTarget(row, manifest, context)),
        usage: result.usage,
        shortcutsEnabled: result.shortcutsEnabled,
        revision: result.revision,
        failed: result.failed !== false || !unique || targets.length !== result.targets.length
      }
    } catch (error) {
      if (!active()) return
      if (error instanceof ApiError && [401, 403, 409].includes(error.status)) {
        this.rejectScope(manifest)
        return
      }
      throw error
    }
  }

  private async run(input: { query: string } | { ids: string[] }, context: Context, publish?: Publish, filter?: Filter) {
    const manifest = this.current()
    if (!manifest || manifest === this.rejected || context.signal.aborted || this.epoch.signal.aborted) return []
    const rejectScope = () => this.rejectScope(manifest)
    const scope = manifest.scope
    const signal = AbortSignal.any([context.signal, this.epoch.signal])
    const active = () => !signal.aborted && scope === this.current()?.scope
    const limit = Math.min(40, Math.max(1, Math.floor(context.limit)))
    const { page, category, repositoryId } = context
    const params = { page, category, repositoryId, limit, scope: manifest.scope }
    // Allow for browser connection contention during page load, but bound the
    // entire search so queued Enter cannot wait one timeout per wave.
    const searchDeadline = "query" in input ? AbortSignal.timeout(6000) : undefined
    let batches: Batch[]

    const dispatch = (group: Descriptor[], body: typeof input) => {
      const [entry] = group
      const failures = group.map(({ id: source }) => ({ source, targets: [], failed: true }))
      const child =
        searchDeadline && !entry.local
          ? AbortSignal.any([signal, searchDeadline, AbortSignal.timeout(3000)])
          : AbortSignal.any([signal, AbortSignal.timeout(1500)])
      const ctx = { ...context, limit, signal: child }
      const request = async (): Promise<Batch[]> => {
        if (child.aborted) return failures
        const local = entry.local ? localProvider(entry) : undefined
        if (entry.local && !local) return failures
        const validate = (owner: Descriptor, response: Omit<Response, "scope">): Batch => {
          const targets = response.targets
            .slice(0, limit)
            .filter(
              (row) =>
                (!("ids" in body) || body.ids.includes(row.id)) &&
                validTarget(row, manifest, context, local ? owner : undefined, "query" in body ? body.query : undefined)
            )
          return { source: owner.id, targets, failed: response.failed, advanced: validAdvanced(response.advancedSearch, owner) }
        }
        if (local) {
          const targets = await ("query" in body ? local.search(body.query, ctx) : local.resolve(body.ids, ctx))
          const advancedSearch = "query" in body ? await local.advancedSearch?.(body.query, ctx) : undefined
          return [validate(entry, { targets, failed: false, advancedSearch })]
        }
        const endpoint = "/api/v1/app/navigation/" + ("query" in body ? "search" : "resolve")
        const sources = group.length === 1 ? { provider: entry.id } : { providers: group.map((source) => source.id) }
        const response = await postJson<Response | { scope: string; batches: Record<string, Omit<Response, "scope">> }>(
          endpoint,
          { ...params, ...body, ...sources },
          child
        )
        if (!active() || child.aborted) return failures
        if (response.scope !== scope) {
          rejectScope()
          return failures
        }
        return group.map((source, i) => {
          const result = "batches" in response ? response.batches[source.id] : group.length === 1 ? response : undefined
          return result ? validate(source, result) : failures[i]
        })
      }
      const cancelled = new Promise<Batch[]>((resolve) => {
        child.addEventListener("abort", () => resolve(failures), { once: true })
      })
      return Promise.race([request(), cancelled])
        .catch((error) => {
          if (active() && !(error instanceof ApiError)) {
            reportHandledError(error, { surface: "navigation", operation: "provider", stage: "request", recoverability: "retryable" })
          }
          if (active() && error instanceof ApiError && [401, 403, 409].includes(error.status)) {
            rejectScope()
          }
          return failures
        })
        .then((results) => {
          for (const batch of results) if (active()) publish?.(batch)
          return results
        })
    }

    if ("query" in input) {
      const query = input.query
      const entries = eligibleProviders(manifest, query, category, filter)
      batches = await searchProviders(entries, query, active, (group) => dispatch(group, input))
    } else {
      const groups = new Map<Descriptor, string[]>()
      for (const id of new Set(input.ids.slice(0, limit))) {
        const owner = ownerFor(id, manifest.providers)
        if (!owner) continue
        if (!groups.has(owner)) groups.set(owner, [])
        groups.get(owner)?.push(id)
      }
      batches = (await Promise.all(Array.from(groups, ([entry, ids]) => dispatch([entry], { ids })))).flat()
    }
    if (!active()) return []
    const targets = batches.flatMap((batch) => batch.targets)
    if ("query" in input) {
      const more = targets.find((row) => row.viewAll)
      const matches = targets.filter((row) => !row.viewAll)
      return more && (limit > 1 || !matches.length) ? [...matches.slice(0, limit - 1), more] : matches.slice(0, limit)
    }
    const byId = new Map(targets.map((target) => [target.id, target]))
    return [...new Set(input.ids.slice(0, limit))].flatMap((id) => byId.get(id) ?? [])
  }
}
