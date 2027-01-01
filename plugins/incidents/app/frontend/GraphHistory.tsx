import { useState, type ReactNode } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { ApiError, getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { CloseIcon } from "@app/components/CloseIcon"
import { Modal } from "@app/components/Modal"
import { useT } from "@app/hooks/useT"
import type { Graph } from "./Graphs"

type Revision = Pick<Graph, "version" | "created_at" | "author" | "actor_kind" | "user_id" | "run_id" | "coworker_id"> & {
  series_count: number
  point_count: number
  change_summary: string
}
export type Detail = { graph: Graph; history: Revision[]; latest: number; archived: boolean; audience: string; writable: boolean }
export type Access = { endpoint: string; audience: string; close: () => void; published?: () => void }

export function graphLink(id: number, version?: number) {
  return `?work=1&source=1&graph=${id}${version !== undefined ? "&version=" + version : ""}#graph`
}

export function useSnapshot(endpoint: string, id?: number, version?: number) {
  return useQuery({
    queryKey: ["incidents", "graphs", endpoint, id, version],
    enabled: !!id,
    queryFn: ({ signal }) => getJson<Detail>(endpoint + "?graph=" + id + (version !== undefined ? "&version=" + version : ""), { signal }),
    gcTime: 0,
    retry: false,
    refetchInterval: 30000
  })
}

export function useGraphAuthor() {
  const { t } = useT("incidents")
  return (row: Pick<Revision, "author" | "actor_kind" | "user_id" | "coworker_id" | "run_id">) =>
    row.coworker_id
      ? t("coworker", { user: row.coworker_id })
      : row.run_id
        ? t("agent", { run: row.run_id, user: row.user_id })
        : row.actor_kind === "agent"
          ? t("chatAgent", { user: row.user_id })
          : row.author || t("human", { user: row.user_id })
}

export function usePublish({ endpoint, audience, close, published }: Access) {
  const client = useQueryClient()
  const [key] = useState(() => crypto.randomUUID())
  return useMutation({
    mutationFn: (data: object) => postJson(endpoint, { payload: { ...data, audience, idempotency_key: key } }),
    onSuccess: () => {
      close()
      void client.invalidateQueries({ queryKey: ["incidents"] })
      published?.()
    },
    onError: () => {
      void client.invalidateQueries({ queryKey: ["incidents", "graphs"] })
    },
    retry: false,
    gcTime: 0
  })
}

export function PublishError({ error, id }: { error: Error | null; id?: number }) {
  const { t } = useT("incidents")
  if (!error) return null
  const conflict = error instanceof ApiError && error.status === 409
  return (
    <p role="alert" className="text-danger">
      {t(conflict ? "graph.conflict" : "graph.failed")}{" "}
      {conflict && id && (
        <a className="underline" target="_blank" rel="noreferrer" href={graphLink(id)}>
          {t("graph.compare")}
        </a>
      )}
    </p>
  )
}

export function GraphModal({ title, close, children, wide }: { title: string; close: () => void; children: ReactNode; wide?: boolean }) {
  const { t } = useT("incidents")
  return (
    <Modal
      open
      label={title}
      onClose={close}
      className={`flex max-h-[92dvh] w-full ${wide ? "max-w-[970px]" : "max-w-[760px]"} flex-col rounded-lg bg-surface text-sm text-text-primary shadow-lg`}
    >
      <header className="flex items-center justify-between border-b border-border px-5 py-3">
        <h2 className="text-lg font-bold">{title}</h2>
        <button type="button" className="p-1 text-text-secondary" aria-label={t("close")} onClick={close}>
          <CloseIcon />
        </button>
      </header>
      {children}
    </Modal>
  )
}

export function GraphHistory({ graph, endpoint, close, view }: { graph: Graph; endpoint: string; close: () => void; view: (version: number) => void }) {
  const { t, i18n } = useT("incidents")
  const author = useGraphAuthor()
  const { data, isError } = useSnapshot(endpoint, graph.id, graph.version)
  return (
    <GraphModal title={t("graph.history")} close={close}>
      <div className="space-y-2 overflow-y-auto p-5 [overflow-wrap:anywhere]">
        <h3 className="font-bold">{graph.title}</h3>
        {isError ? (
          <p role="alert">{t("graph.unavailable")}</p>
        ) : (
          data?.history.map((row) => (
            <div key={row.version} className="flex flex-wrap items-center justify-between gap-2 border-b border-border py-3">
              <div className="min-w-0 flex-1 basis-60">
                <strong>
                  v{row.version}
                  {row.version === data.latest && " · " + t("graph.current")} <span className="ml-2">{row.change_summary}</span>
                </strong>
                <p className="text-xs text-text-secondary">
                  {author(row)} · {new Date(row.created_at).toLocaleString(i18n.language)} · {t("graph.seriesCount", { count: row.series_count })} ·{" "}
                  {t("graph.pointCount", { count: row.point_count })}
                </p>
              </div>
              <Button size="sm" variant="secondary" disabled={graph.version === row.version} onClick={() => view(row.version)}>
                {graph.version === row.version ? t("graph.viewing") : t("graph.view", { version: row.version })}
              </Button>
            </div>
          ))
        )}
        <p>{t("graph.historyHelp")}</p>
      </div>
    </GraphModal>
  )
}

export function GraphConfirmation({ graph, latest, archive, ...access }: Access & { graph: Graph; latest: number; archive: boolean }) {
  const { t } = useT("incidents")
  const save = usePublish(access)
  const args = { version: graph.version, next: latest + 1 }
  return (
    <GraphModal title={t(archive ? "graph.archive" : "graph.restore", args)} close={() => !save.isPending && access.close()}>
      <p className="p-5">{t(archive ? "graph.archiveHelp" : "graph.restoreHelp", args)}</p>
      <footer className="flex flex-wrap justify-end gap-3 border-t border-border p-4">
        <PublishError error={save.error} id={graph.id} />
        <Button size="sm" variant="secondary" disabled={save.isPending} onClick={access.close}>
          {t("cancel")}
        </Button>
        <Button
          size="sm"
          disabled={save.isPending}
          onClick={() => save.mutate({ id: graph.id, expected_version: latest, ...(archive ? { archive: true } : { restore_version: graph.version }) })}
        >
          {t(archive ? "graph.archive" : "graph.confirm")}
        </Button>
      </footer>
    </GraphModal>
  )
}
