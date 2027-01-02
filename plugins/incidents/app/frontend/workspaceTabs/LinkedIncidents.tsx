import { useActionContext } from "@app/actions/ActionScope"
import { useState } from "react"
import { Button } from "@app/components/Button"
import { Picker } from "../GroupChat"
import { ActionHost } from "../ActionHost"
import type { PluginWorkspaceTabProps } from "@app/pluginWorkspaceTabs"
import { useQuery } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { getJson } from "@app/api/client"
import { useT } from "@app/hooks/useT"

type Context = { incidents: { level: string; display_id: string; title: string; web_path: string }[] }

export default function LinkedIncidents({ payload }: PluginWorkspaceTabProps) {
  const session = useActionContext()?.snapshot()
  if (session && (!session.plugins.includes("incidents") || session.account !== payload.chat.current_user_id)) return null
  return <LinkedGroup key={payload.chat.id + ":" + payload.chat.current_user_id} payload={payload} />
}

function LinkedGroup({ payload }: PluginWorkspaceTabProps) {
  const { t } = useT("incidents")
  const [choice, choose] = useState<string>()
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
      <ActionHost />
      {data.incidents.map((item) => (
        <li key={item.display_id}>
          <Link className="break-words text-brand hover:underline" to={item.web_path}>
            {item.display_id} · {item.level} · {item.title}
          </Link>
          <div className="mt-2">
            <Button variant="secondary" onClick={() => choose(choice === item.display_id ? undefined : item.display_id)}>
              {t(choice === item.display_id ? "cancel" : "selectChatEvidence")}
            </Button>
            {choice === item.display_id && <Picker key={path} path={"/api/v1/app/incidents/" + item.display_id + "/chat"} close={() => choose(undefined)} />}
          </div>
        </li>
      ))}
    </ul>
  )
}
