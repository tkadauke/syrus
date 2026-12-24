import { useEffect, useState } from "react"
import { useT } from "@app/hooks/useT"
import { formatDuration } from "./format"

type ElapsedBarProps = {
  elapsedMs: number | null
  deadlineMs: number | null
  // Whether the clock is still running: a running bar counts up between
  // updates so it stays live without waiting for the next step.
  active: boolean
  label: string
}

// Elapsed time against a deadline. Past the deadline the bar is full and
// marked overdue; with no deadline only the elapsed time is shown.
export function ElapsedBar({ elapsedMs, deadlineMs, active, label }: ElapsedBarProps) {
  const { t } = useT("monitors")
  const [anchor, setAnchor] = useState(() => ({ elapsedMs, at: Date.now() }))
  const [now, setNow] = useState(() => Date.now())

  useEffect(() => {
    const at = Date.now()
    setAnchor({ elapsedMs, at })
    setNow(at)
  }, [elapsedMs])

  useEffect(() => {
    if (!active) return undefined
    const timer = window.setInterval(() => setNow(Date.now()), 1000)
    return () => window.clearInterval(timer)
  }, [active])

  if (elapsedMs == null) return <span className="text-text-muted">—</span>

  const elapsed = elapsedMs + (active ? Math.max(0, now - anchor.at) : 0)
  const overdue = deadlineMs != null && elapsed > deadlineMs
  const percent = deadlineMs ? Math.min(100, Math.round((elapsed / deadlineMs) * 100)) : 0

  return (
    <div className="min-w-32 space-y-1">
      <div className="flex items-baseline justify-between gap-2 text-xs">
        <span className={overdue ? "font-medium text-danger-text" : "text-text-primary"}>{formatDuration(elapsed)}</span>
        {deadlineMs != null ? <span className="text-text-muted">{t("deadline_of", { deadline: formatDuration(deadlineMs) })}</span> : null}
      </div>
      {deadlineMs != null ? (
        <div
          aria-label={label}
          aria-valuemax={deadlineMs}
          aria-valuemin={0}
          aria-valuenow={Math.min(elapsed, deadlineMs)}
          className="h-1.5 w-full overflow-hidden rounded bg-surface-subtle"
          role="progressbar"
        >
          <div className={`h-full ${overdue ? "bg-danger-text" : "bg-brand"}`} style={{ width: `${percent}%` }} />
        </div>
      ) : null}
    </div>
  )
}
