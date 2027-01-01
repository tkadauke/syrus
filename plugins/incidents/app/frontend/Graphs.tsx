import { useEffect, useState } from "react"
import { useInfiniteQuery, useMutation } from "@tanstack/react-query"
import { getJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Modal } from "@app/components/Modal"
import { Markdown } from "@app/lib/Markdown"
import { useT } from "@app/hooks/useT"
import { GraphPlot, type Plot } from "./GraphPlot"
import { GraphDialog } from "./GraphDialog"
import type { Series } from "./graphImport"
import { type Detail, GraphConfirmation, GraphHistory, graphLink, useGraphAuthor, useSnapshot } from "./GraphHistory"

export type Graph = {
  archived?: boolean
  actor_kind?: string
  run_id?: number
  coworker_id?: number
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

function download(graph: Graph) {
  const quote = (text: string) => '"' + text.replace(/^([=+@\-\s])/, "'$1").replaceAll('"', '""') + '"'
  const rows = graph.series.flatMap((line) =>
    line.points.map(([stamp, value]) => [new Date(stamp).toISOString(), quote(line.name), value ?? "", quote(line.unit)].join(","))
  )
  const url = URL.createObjectURL(new Blob([["timestamp,series,value,unit", ...rows].join("\r\n")], { type: "text/csv" }))
  const link = document.createElement("a")
  link.href = url
  link.download = `graph-${graph.id}-v${graph.version}.csv`
  link.click()
  URL.revokeObjectURL(url)
}

type Selection = { id: number; version?: number }
type Dialog = { action: "edit" | "restore" | "archive"; graph: Graph; latest: number; audience: string }
type Controls = { setDialog: (draft: Dialog) => void; endpoint: string; audience: string; writable: boolean; select: (target: Selection) => void }
function GraphCard({
  graph,
  setDialog,
  latest = graph.version,
  archived = graph.archived,
  endpoint,
  audience,
  writable,
  select
}: Controls & { graph: Graph; latest?: number; archived?: boolean }) {
  // A tab can outlive an access grant or an irreversible redaction.
  const csv = useMutation({
    mutationFn: async () => {
      const current = await getJson<Detail>(endpoint + "?graph=" + graph.id + "&version=" + graph.version)
      download(current.graph)
    },
    retry: false,
    gcTime: 0
  })
  const [history, setHistory] = useState(false)
  function open(action: "edit" | "restore" | "archive") {
    setExpanded(false)
    setDialog({ action, graph, latest, audience })
  }
  const old = graph.version !== latest

  const { t, i18n } = useT("incidents")
  const [expanded, setExpanded] = useState(false)
  const [minutes, setMinutes] = useState(0)
  const [hidden, setHidden] = useState<number[]>([])
  const times = graph.series.flatMap((line) => line.points.map(([stamp]) => stamp))
  const date = (stamp: number) => new Date(stamp).toISOString().slice(0, 10)
  const start = date(Math.min(...times)),
    end = date(Math.max(...times))
  const author = useGraphAuthor()(graph)
  const card = (wide: boolean) => (
    <Card role="group" aria-label={graph.title} className="space-y-3 [overflow-wrap:anywhere]">
      <div>
        <div className="flex flex-wrap items-center gap-2">
          <h3 className="text-base font-bold">{graph.title}</h3>
          <button
            type="button"
            className="rounded border border-border bg-page px-2 py-1 text-xs font-semibold text-brand"
            onClick={() => {
              setExpanded(false)
              setHistory(true)
            }}
          >
            {t("graph.version", { version: graph.version })} <span aria-hidden>⌄</span>
          </button>
          <span className="ml-auto rounded bg-page px-2 text-xs text-text-secondary">{t("graph.local")}</span>
          <button
            type="button"
            className="p-1 text-text-secondary hover:text-brand"
            aria-label={t("graph.download")}
            disabled={csv.isPending}
            onClick={() => csv.mutate()}
          >
            <svg aria-hidden width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5">
              <path d="M8 1v9m-4-4 4 4 4-4M2 10v4h12v-4" />
            </svg>
          </button>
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
      {csv.isError && (
        <p role="alert" className="text-danger">
          {t("graph.unavailable")}
        </p>
      )}
      {(old || archived) && (
        <div className="flex flex-wrap items-center gap-2 rounded bg-warning-surface p-2 text-warning-text">
          <span className="mr-auto">
            {archived && t("graph.archived") + " · "}
            {t("graph.inspect", { version: graph.version, latest })}
          </span>
          {old && (
            <Button size="sm" variant="secondary" onClick={() => select({ id: graph.id })}>
              {t("graph.latest")}
            </Button>
          )}
          {writable && (
            <Button size="sm" onClick={() => open("restore")}>
              {t("graph.restore", { version: graph.version })}
            </Button>
          )}
        </div>
      )}
      <GraphPlot series={graph.series} plot={graph.plot} label={graph.title} inspection={{ minutes, setMinutes, hidden, setHidden, expanded: wide }} />
      <Markdown text={graph.caption} linkifySlugs={false} highlightCode={false} />
      <footer className="flex flex-wrap items-center gap-2 border-t border-border pt-3 text-xs text-text-secondary">
        <span aria-hidden className="rounded-full bg-page p-1 font-semibold text-brand">
          {author.slice(0, 2).toUpperCase()}
        </span>
        {author} · {graph.source} ·{" "}
        <time dateTime={graph.created_at}>{new Date(graph.created_at).toLocaleString(i18n.language, { dateStyle: "medium", timeStyle: "short" })}</time>
        <a className="ml-auto text-brand hover:underline" href={graphLink(graph.id, graph.version)}>{`graph:${graph.id}:v${graph.version}`}</a>
        {writable && !old && !archived && (
          <>
            <button type="button" className="text-text-secondary hover:underline" onClick={() => open("archive")}>
              {t("graph.archive")}
            </button>
            <button type="button" className="inline-flex items-center gap-1 font-semibold text-brand hover:underline" onClick={() => open("edit")}>
              <svg aria-hidden width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5">
                <path d="M2 11l9-9 3 3-9 9H2zM9 4l3 3" />
              </svg>
              {t("edit")}
            </button>
          </>
        )}
      </footer>
    </Card>
  )
  return (
    <>
      {card(false)}
      {history && (
        <GraphHistory
          graph={graph}
          endpoint={endpoint}
          close={() => setHistory(false)}
          view={(version) => {
            setHistory(false)
            select({ id: graph.id, version })
          }}
        />
      )}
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

function focusGraph(node: HTMLDivElement | null) {
  node?.scrollIntoView?.({ block: "start" })
}

export function Graphs({
  reference,
  merged,
  target,
  navigate
}: {
  reference: string
  merged?: boolean
  target?: Selection
  navigate?: (target: Selection) => void
}) {
  const [dialog, setDialog] = useState<Dialog>()
  const [local, setLocal] = useState<Selection>()
  const selected = target ?? local
  const select = navigate ?? setLocal
  const { t } = useT("incidents")
  const [audience, setAudience] = useState<string>()
  const endpoint = "/api/v1/app/incidents/" + reference + "/graphs"
  const detail = useSnapshot(endpoint, selected?.id, selected?.version)
  // A new publication can push the edited graph off the loaded pages.
  const draftAccess = useSnapshot(endpoint, dialog?.graph.id)
  const denied = draftAccess.isError || draftAccess.data?.writable === false
  useEffect(() => {
    if (denied) setDialog(undefined)
  }, [denied])
  const query = useInfiniteQuery({
    queryKey: ["incidents", "graphs", reference],
    initialPageParam: null as number | null,
    queryFn: ({ signal, pageParam }) => getJson<Page>(endpoint + (pageParam ? "?before=" + pageParam : ""), { signal }),
    getNextPageParam: (page) => page.next_before,
    gcTime: 0,
    retry: false,
    refetchInterval: 30000
  })
  if (query.isError) return <p role="alert">{t("graph.unavailable")}</p>
  if (!query.data) return <Skeleton className="h-20" />
  const first = query.data.pages[0]
  const graphs = query.data.pages.flatMap((page) => page.graphs ?? [])
  const writable = first.writable && !merged
  const others = graphs.filter((g) => g.id !== selected?.id)
  const access = {
    endpoint,
    audience: dialog?.audience ?? first.audience,
    close: () => setDialog(undefined),
    published: () => {
      if (dialog && dialog.action !== "archive") select({ id: dialog.graph.id })
    }
  }
  const archived = others.filter((g) => g.archived)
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
      {!selected && !graphs.length && <Card className="text-center text-text-secondary">{t(writable ? "graph.empty" : "graph.none")}</Card>}
      {selected &&
        (detail.isError || !selected.id ? (
          <p role="alert">{t("graph.unavailable")}</p>
        ) : detail.data ? (
          <div id="graph" ref={focusGraph} key={selected.id + "-" + detail.data.graph.version} className="scroll-mt-24">
            <GraphCard
              setDialog={setDialog}
              graph={detail.data.graph}
              latest={detail.data.latest}
              archived={detail.data.archived}
              endpoint={endpoint}
              audience={detail.data.audience}
              writable={detail.data.writable && !merged}
              select={select}
            />
          </div>
        ) : (
          <Skeleton className="h-20" />
        ))}
      {archived.length > 0 && (
        <details>
          <summary className="cursor-pointer text-brand">
            {t("graph.archived")} ({archived.length})
          </summary>
          {archived.map((g) => (
            <button type="button" key={g.id} className="block py-2 text-brand" onClick={() => select({ id: g.id })}>
              {g.title} · v{g.version}
            </button>
          ))}
        </details>
      )}
      {others
        .filter((g) => !g.archived)
        .map((graph) => (
          <GraphCard
            setDialog={setDialog}
            key={graph.id + "-" + graph.version}
            graph={graph}
            endpoint={endpoint}
            audience={first.audience}
            writable={writable}
            select={select}
          />
        ))}
      {query.hasNextPage && (
        <Button variant="secondary" disabled={query.isFetchingNextPage} onClick={() => query.fetchNextPage()}>
          {t("graph.more")}
        </Button>
      )}
      {writable &&
        !denied &&
        dialog &&
        (dialog.action === "edit" ? (
          <GraphDialog {...access} graph={dialog.graph} />
        ) : (
          <GraphConfirmation {...access} graph={dialog.graph} latest={dialog.latest} archive={dialog.action === "archive"} />
        ))}
      {audience && writable && <GraphDialog endpoint={endpoint} audience={audience} close={() => setAudience(undefined)} />}
    </section>
  )
}
