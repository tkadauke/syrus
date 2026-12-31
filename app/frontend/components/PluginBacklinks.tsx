import { useQuery, type QueryClient } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { getJson } from "../api/client"
import { fetchSidebarPluginPages } from "../api/sidebarPages"

type Props = { type: string; id: number }
type Links = { links: { path: string; label: string }[] }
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

export function PluginBacklinks({ type, id }: Props) {
  // The signed-in shell owns discovery. Never fetch plugin data for an absent page.
  const { data } = useQuery({ queryKey: ["sidebar", "plugin_pages"], queryFn: fetchSidebarPluginPages, enabled: false })
  return (
    data?.pages?.map((page) =>
      page.backlinks_api_path && page.backlink_types?.includes(type) ? (
        <Backlinks key={page.id} endpoint={page.backlinks_api_path} type={type} id={id} label={page.label} />
      ) : null
    ) ?? null
  )
}

function Backlinks({ endpoint, type, id, label }: Props & { endpoint: string; label: string }) {
  const { data, isError } = useQuery({
    queryKey: ["pluginBacklinks", endpoint, type, id],
    queryFn: ({ client, signal }) => fetchBacklinks(client, endpoint, type, id, signal),
    retry: false,
    gcTime: 0,
    refetchInterval: (query) => (query.state.data?.links?.length ? 30000 : false)
  })
  if (isError || !data?.links?.length) return null
  return (
    <nav aria-label={label} className="flex min-w-0 flex-wrap gap-x-4 gap-y-1 text-sm">
      {data.links.map(({ path, label }, index) => (
        <Link className="break-words text-brand hover:underline" key={index} to={path}>
          {label}
        </Link>
      ))}
    </nav>
  )
}
