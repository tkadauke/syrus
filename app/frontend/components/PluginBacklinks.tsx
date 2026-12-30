import { useQuery } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { getJson } from "../api/client"
import { fetchSidebarPluginPages } from "../api/sidebarPages"

type Props = { type: string; id: number }
type Links = { links: { path: string; label: string }[] }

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
  const query = new URLSearchParams({ target_type: type, target_ref: String(id) })
  const { data, isError } = useQuery({
    queryKey: ["pluginBacklinks", endpoint, type, id],
    queryFn: ({ signal }) => getJson<Links>(endpoint + "?" + query, { signal }),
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
