import { Link, useLocation } from "react-router-dom"
import { useT } from "@app/hooks/useT"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import type { HistoryKind, HistoryRun } from "../api/monitors"
import { formatDuration } from "./format"

const KIND_CLASSES: Record<HistoryKind, string> = {
  passed: "bg-green-500",
  flaked: "bg-amber-500",
  failed: "bg-red-500",
  cancelled: "bg-gray-400",
  interrupted: "bg-amber-300",
  queued: "bg-gray-300",
  running: "bg-blue-500"
}

export const HISTORY_KINDS: HistoryKind[] = ["passed", "flaked", "failed", "cancelled", "interrupted"]

// The history as a strip of marks, oldest on the left, one per run: a pass, a
// flake (a failure its confirmation repeat did not reproduce) or a failure.
// Each mark opens the run inspector.
export function RunTimeline({ runs }: { runs: HistoryRun[] }) {
  const { t } = useT("monitors")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const ordered = [...runs].reverse()

  if (runs.length === 0) return <p className="text-sm text-text-muted">{t("history_empty")}</p>

  const counts = HISTORY_KINDS.map((kind) => ({ kind, count: runs.filter((run) => run.kind === kind).length })).filter((entry) => entry.count > 0)

  return (
    <div className="space-y-3">
      <ul aria-label={t("timeline_aria")} className="flex flex-wrap gap-1" data-testid="run-timeline">
        {ordered.map((run) => (
          <li key={run.id}>
            <Link
              aria-label={t("timeline_run_label", { id: run.id, kind: t(`history_kind_${run.kind}`) })}
              className={`block h-6 w-2.5 rounded-sm ${KIND_CLASSES[run.kind]}`}
              data-kind={run.kind}
              title={`#${run.id} · ${t(`history_kind_${run.kind}`)} · ${formatDuration(run.duration_ms)}`}
<<<<<<< HEAD
              to={withRoutePrefix(`/monitors/runs/${run.id}`, prefix)}
=======
              to={withRoutePrefix(`/admin/monitors/runs/${run.id}`, prefix)}
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
            />
          </li>
        ))}
      </ul>
      <ul aria-label={t("timeline_legend_aria")} className="flex flex-wrap gap-4 text-xs text-text-muted">
        {counts.map(({ kind, count }) => (
          <li className="flex items-center gap-1.5" key={kind}>
            <span aria-hidden className={`inline-block h-2.5 w-2.5 rounded-sm ${KIND_CLASSES[kind]}`} />
            {t("timeline_legend_entry", { kind: t(`history_kind_${kind}`), count })}
          </li>
        ))}
      </ul>
    </div>
  )
}
