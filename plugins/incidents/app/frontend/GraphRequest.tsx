import { useState } from "react"
import { useMutation } from "@tanstack/react-query"
import { useNavigate } from "react-router-dom"
import { createChat } from "@app/api/chats"
import { Button } from "@app/components/Button"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import { GraphModal } from "./GraphHistory"
import { GraphPlot } from "./GraphPlot"
import type { Graph } from "./Graphs"

export type Repository = { id: number; slug: string }

export function GraphRequest({ reference, graph, repositories, close }: { reference: string; graph: Graph; repositories: Repository[]; close: () => void }) {
  const { t } = useT("incidents")
  const navigate = useNavigate()
  const [repository, setRepository] = useState(String(repositories[0].id))
  const [request, setRequest] = useState(() => t("graph.prompt"))
  const context = `${reference} · graph:${graph.id}:v${graph.version}`
  const chat = useMutation({
    mutationFn: () => createChat({ repositoryId: repository, text: context + "\n" + request.trim() }),
    onSuccess: ({ redirect_to }) => navigate(redirect_to),
    retry: false,
    gcTime: 0
  })
  return (
    <GraphModal
      title={t("graph.ask")}
      close={() => {
        if (!chat.isPending) close()
      }}
    >
      <div className="space-y-3 overflow-y-auto p-5">
        <h3 className="font-semibold [overflow-wrap:anywhere]">
          {graph.title} · {context}
        </h3>
        <GraphPlot label={graph.title} plot={graph.plot} series={graph.series} markers={[...(graph.milestones ?? []), ...(graph.markers ?? [])]} />
        <label className="block">
          {t("resources.repository")}
          <Select value={repository} onChange={(e) => setRepository(e.target.value)} disabled={chat.isPending}>
            {repositories.map((repo) => (
              <option key={repo.id} value={repo.id}>
                {repo.slug}
              </option>
            ))}
          </Select>
        </label>
        <label className="block">
          {t("graph.request")}
          <Textarea rows={4} value={request} onChange={(e) => setRequest(e.target.value)} disabled={chat.isPending} />
        </label>
        <p className="text-xs text-text-secondary">{t("graph.askHelp")}</p>
        {chat.isError && (
          <p role="alert" className="text-danger">
            {t("chatUnavailable")}
          </p>
        )}
      </div>
      <footer className="flex flex-wrap justify-end gap-2 border-t border-border px-5 py-3">
        <Button variant="secondary" disabled={chat.isPending} onClick={close}>
          {t("cancel")}
        </Button>
        <Button disabled={!request.trim() || chat.isPending || !repositories.some((repo) => String(repo.id) === repository)} onClick={() => chat.mutate()}>
          {t("graph.send")}
        </Button>
      </footer>
    </GraphModal>
  )
}
