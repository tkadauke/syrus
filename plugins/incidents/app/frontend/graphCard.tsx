import { useQuery } from "@tanstack/react-query"
import { getJson } from "@app/api/client"
import { useT } from "@app/hooks/useT"
import { isPlainObject, type ToolCardRenderer } from "@app/pluginToolCards"
import { graphLink } from "./graphLink"

type Links = { incident: string; links: [number, number][] }

function GraphLinks({ token, chat }: { token?: string; chat?: number | string }) {
  const { t } = useT("incidents")
  const { data, isError } = useQuery({
    queryKey: ["incidents", "graph-card", chat, token],
    enabled: !!chat && !!token,
    queryFn: ({ signal }) => getJson<Links>(`/api/v1/app/incident_graph_cards/${chat}?token=${encodeURIComponent(token ?? "")}`, { signal }),
    retry: false,
    gcTime: 0,
    refetchInterval: 30000
  })
  if (!chat || !token || isError) return <p>{t("graph.unavailable")}</p>
  if (data && !data.links.length) return <p>{t("graph.none")}</p>
  return (
    <ul>
      {data?.links.map(([id, version]) => (
        <li className="flex flex-wrap gap-2" key={id + "-" + version}>
          <a className="text-brand hover:underline" href={"/incidents/" + data.incident + graphLink(id, version)}>
            {data.incident} · graph:{id}:v{version}
          </a>
          <a className="text-brand hover:underline" href={"/incidents/" + data.incident + graphLink(id)}>
            {t("graph.latest")}
          </a>
        </li>
      ))}
    </ul>
  )
}

export function graphCard(toolName: string, readOnly: boolean): ToolCardRenderer {
  return {
    toolName,
    readOnly,
    argumentSummary: () => "",
    collapsedSummary: () => "",
    renderExpanded: ({ parsedResult, resultError, chatSessionId }) => {
      const token = !resultError && isPlainObject(parsedResult) && typeof parsedResult.private_card === "string" ? parsedResult.private_card : undefined
      return <GraphLinks chat={chatSessionId} token={token} />
    }
  }
}

export const examples = [{ id: "unavailable", label: "Unavailable", resultBody: "Unavailable", resultError: true }]
