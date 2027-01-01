import { queryOptions, useQueries, useQuery, type QueryClient } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { getJson } from "../api/client"
import { fetchSidebarPluginPages } from "../api/sidebarPages"

type Props = { type: string; id: number }
export type PluginLink = { path: string; label: string }
type Links = { links: PluginLink[]; actions?: PluginLink[] }
type Batch = { ids: Map<number, AbortSignal>; result: Promise<Record<string, Links>> }
const queues = new WeakMap<QueryClient, Map<string, Batch>>()

// Rows keep independent query lifetimes. Coalesce mounts and polling within
// the same client without letting one unmount cancel its siblings' request.
async function fetchBacklinks(client: QueryClient, endpoint: string, type: string, id: number, signal: AbortSignal) {
  let queue = queues.get(client)
  if (!queue) {
    queue = new Map()
    queues.set(client, queue)
  }
  const key = endpoint + "?" + new URLSearchParams({ target_type: type })
  let batch = queue.get(key)
  if (!batch || batch.ids.size >= 100) {
    const ids = new Map<number, AbortSignal>()
    const result = new Promise<void>((resolve) => setTimeout(resolve, 10)).then(async () => {
      if (queue.get(key)?.ids === ids) queue.delete(key)
      for (const [ref, request] of ids) if (request.aborted) ids.delete(ref)
      if (!ids.size) return {} as Record<string, Links>
      if (ids.size === 1) {
        const [[ref, request]] = ids
        return { [ref]: await getJson<Links>(key + "&target_ref=" + ref, { signal: request }) }
      }
      const data = await getJson<{ targets: Record<string, Links> }>(key + "&target_refs=" + [...ids.keys()].join(","))
      return data.targets
    })
    batch = { ids, result }
    queue.set(key, batch)
  }
  batch.ids.set(id, signal)
  return (await batch.result)[id] ?? { links: [] }
}

export function PluginBacklinks(props: Props) {
  return usePluginBacklinks(props).backlinks
}

function backlinkQuery(endpoint: string, type: string, id: number) {
  return queryOptions({
    queryKey: ["pluginBacklinks", endpoint, type, id],
    queryFn: ({ client, signal }) => fetchBacklinks(client, endpoint, type, id, signal),
    retry: false,
    gcTime: 0,
    refetchInterval: (query) => (query.state.data?.links?.length || query.state.data?.actions?.length ? 30000 : false)
  })
}

export function usePluginBacklinks({ type, id }: Props) {
  // The signed-in shell owns discovery. Never fetch plugin data for an absent page.
  const { data } = useQuery({ queryKey: ["sidebar", "plugin_pages"], queryFn: fetchSidebarPluginPages, enabled: false })
  const providers = (data?.pages ?? []).flatMap((page) =>
    page.backlinks_api_path && page.backlink_types?.includes(type)
      ? [{ id: page.id, label: page.label, query: backlinkQuery(page.backlinks_api_path, type, id) }]
      : []
  )
  const results = useQueries({ queries: providers.map((provider) => provider.query) })
  const actions: PluginLink[] = []
  const backlinks = results.map(({ data, isError }, index) => {
    if (isError || !data) return null
    if (data.actions) actions.push(...data.actions)
    if (!data.links?.length) return null
    const provider = providers[index]
    return (
      <nav aria-label={provider.label} className="flex min-w-0 flex-wrap gap-x-4 gap-y-1 text-sm" key={provider.id}>
        {data.links.map(({ path, label }, index) => (
          <Link className="break-words text-brand hover:underline" key={index} to={path}>
            {label}
          </Link>
        ))}
      </nav>
    )
  })
  return { backlinks, actions }
}
