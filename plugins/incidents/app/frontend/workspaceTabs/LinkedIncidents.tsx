import type { PluginWorkspaceTabProps } from "@app/pluginWorkspaceTabs"
import { useQuery } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { getJson } from "@app/api/client"
import { useT } from "@app/hooks/useT"

type Context = { incidents: { level: string; display_id: string; title: string; web_path: string }[] }

export default function LinkedIncidents({ payload }: PluginWorkspaceTabProps) {
  const { t } = useT("incidents")
  const path = "/api/v1/app/incident_chats/" + payload.chat.id
  const { data, isError } = useQuery({
    queryKey: ["incidents", path, payload.chat.current_user_id],
    queryFn: ({ signal }) => getJson<Context>(path, { signal }),
    gcTime: 0,
    retry: false,
    refetchInterval: 30000
  })
  if (isError || !data?.incidents.length) return <p className="p-4">{t("empty")}</p>
  return (
    <ul className="space-y-3 p-4">
      {data.incidents.map((item) => (
        <li key={item.display_id}>
          <Link className="break-words text-brand hover:underline" to={item.web_path}>
            {item.display_id} · {item.level} · {item.title}
          </Link>
        </li>
      ))}
    </ul>
  )
}
