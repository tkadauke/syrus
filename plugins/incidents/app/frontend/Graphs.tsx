import { useState } from "react"
import { useInfiniteQuery } from "@tanstack/react-query"
import { getJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Modal } from "@app/components/Modal"
import { Markdown } from "@app/lib/Markdown"
import { useT } from "@app/hooks/useT"
import { GraphPlot, type Plot } from "./GraphPlot"
import { GraphDialog } from "./GraphDialog"
import type { Series } from "./graphImport"

type Graph = {
  id: number
  title: string
  caption: string
  unit: string
  source: string
  author: string | null
  user_id: number
  created_at: string
  version: number
  plot: Plot
  series: Series[]
}
type Page = { graphs: Graph[]; writable: boolean; audience: string; next_before: number | null }

function GraphCard({ graph }: { graph: Graph }) {
  const { t, i18n } = useT("incidents")
  const [expanded, setExpanded] = useState(false)
  const [minutes, setMinutes] = useState(0)
  const [hidden, setHidden] = useState<number[]>([])
  const times = graph.series.flatMap((line) => line.points.map(([stamp]) => stamp))
  const date = (stamp: number) => new Date(stamp).toISOString().slice(0, 10)
  const start = date(Math.min(...times)),
    end = date(Math.max(...times))
  const author = graph.author || t("human", { user: graph.user_id })
  const card = (wide: boolean) => (
    <Card role="group" aria-label={graph.title} className="space-y-3 [overflow-wrap:anywhere]">
      <div>
        <div className="flex flex-wrap items-center gap-2">
          <h3 className="text-base font-bold">{graph.title}</h3>
          <span className="rounded border border-border bg-page px-2 text-xs text-brand">{t("graph.version", { version: graph.version })}</span>
          <span className="ml-auto rounded bg-page px-2 text-xs text-text-secondary">{t("graph.local")}</span>
          <button
            type="button"
            className="p-1 text-text-secondary hover:text-brand"
            aria-label={t(wide ? "close" : "graph.expand")}
            onClick={() => setExpanded(!wide)}
          >
            <svg aria-hidden width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5">
              <path d={wide ? "M3 3L13 13M3 13L13 3" : "M2 6V2H6M10 2H14V6M14 10V14H10M6 14H2V10"} />
            </svg>
          </button>
        </div>
        <p className="mt-1 text-xs text-text-secondary">
          {start}
          {start !== end && " – " + end} · UTC · {graph.unit}
        </p>
      </div>
      <GraphPlot series={graph.series} plot={graph.plot} label={graph.title} inspection={{ minutes, setMinutes, hidden, setHidden, expanded: wide }} />
      <Markdown text={graph.caption} linkifySlugs={false} highlightCode={false} />
      <footer className="flex flex-wrap items-center gap-2 border-t border-border pt-3 text-xs text-text-secondary">
        <span aria-hidden className="rounded-full bg-page p-1 font-semibold text-brand">
          {author.slice(0, 2).toUpperCase()}
        </span>
        {author} · {graph.source} ·{" "}
        <time dateTime={graph.created_at}>{new Date(graph.created_at).toLocaleString(i18n.language, { dateStyle: "medium", timeStyle: "short" })}</time>
      </footer>
    </Card>
  )
  return (
    <>
      {card(false)}
      <Modal
        open={expanded}
        label={graph.title}
        onClose={() => setExpanded(false)}
        className="max-h-[94dvh] w-full max-w-[94vw] overflow-y-auto rounded bg-surface shadow-lg"
      >
        {expanded && card(true)}
      </Modal>
    </>
  )
}

export function Graphs({ reference, merged }: { reference: string; merged?: boolean }) {
  const { t } = useT("incidents")
  const [audience, setAudience] = useState<string>()
  const endpoint = "/api/v1/app/incidents/" + reference + "/graphs"
  const query = useInfiniteQuery({
    queryKey: ["incidents", "graphs", reference],
    initialPageParam: null as number | null,
    queryFn: ({ signal, pageParam }) => getJson<Page>(endpoint + (pageParam ? "?before=" + pageParam : ""), { signal }),
    getNextPageParam: (page) => page.next_before,
    gcTime: 0,
    retry: false,
    refetchInterval: 30000
  })
  if (query.isError) return <p role="alert">{t("unavailable")}</p>
  if (!query.data) return <Skeleton className="h-20" />
  const first = query.data.pages[0]
  const graphs = query.data.pages.flatMap((page) => page.graphs ?? [])
  const writable = first.writable && !merged
  return (
    <section className="space-y-3">
      <div className="flex flex-wrap items-center gap-3">
        <h2 className="text-lg font-bold">{t("graph.heading")}</h2>
        <span className="text-xs text-text-secondary">
          {graphs.length}
          {query.hasNextPage && "+"}
        </span>
        {writable && (
          <Button size="sm" className="ml-auto" onClick={() => setAudience(first.audience)}>
            <span aria-hidden>＋</span>
            {t("graph.add")}
          </Button>
        )}
      </div>
      {!graphs.length && <Card className="text-center text-text-secondary">{t(writable ? "graph.empty" : "graph.none")}</Card>}
      {graphs.map((graph) => (
        <GraphCard key={graph.id} graph={graph} />
      ))}
      {query.hasNextPage && (
        <Button variant="secondary" disabled={query.isFetchingNextPage} onClick={() => query.fetchNextPage()}>
          {t("graph.more")}
        </Button>
      )}
      {audience && writable && <GraphDialog endpoint={endpoint} audience={audience} close={() => setAudience(undefined)} />}
    </section>
  )
}
