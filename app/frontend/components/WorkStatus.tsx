import { useT } from "../hooks/useT"
import { resolveJobStatus, type JobStage, type WorkStatus } from "../lib/workStatus"
import { Badge, Pill } from "./ui/Pill"
import "./WorkStatus.css"

type Props = { status: WorkStatus; striped?: boolean }

const paths = {
  inbox: "M2 11 5 4h10l3 7v5H2z M2 11h5l1 2h4l1-2h5",
  question: "M7 7a3 3 0 1 1 5 2l-2 2v1 M10 15h.1",
  search: "M13 8a5 5 0 1 1-10 0 5 5 0 1 1 10 0 M12 12l5 5",
  clock: "M10 5.5V10l3 2",
  terminal: "M3 5l5 5-5 5",
  tray: "M3 14v3h14v-3",
  wrench: "M13 2a5 5 0 0 0-6 6l-5 5 4 4 5-5a5 5 0 0 0 6-6l-3 3-4-4z",
  pause: "M7 7v6m6-6v6",
  review: "M1 10Q10-3 19 10 10 23 1 10Z M13 10a3 3 0 1 1-6 0 3 3 0 1 1 6 0",
  error: "M10 6v5m0 3h.1",
  approval: "M6 10l3 3 5-6",
  check: "M3 10l5 5 9-10",
  stop: "M6 10h8",
  skip: "M4 5l8 5-8 5z M15 5v10",
  lock: "M4 9h12v8H4z M6 9V6a4 4 0 0 1 8 0v3",
  play: "M6 4v12l9-6z"
}

export function WorkStatusIcon({ status: { icon, motion, tone }, striped = false }: Props) {
  const animation = striped && motion === "dock" ? "still" : motion
  return (
    <svg
      aria-hidden="true"
      width="14"
      height="14"
      viewBox="0 0 20 20"
      fill="none"
      stroke="currentColor"
      style={{ color: `var(--color-${tone}-text)` }}
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="shrink-0"
    >
      {["clock", "pause", "approval", "error", "stop"].includes(icon) && <circle cx="10" cy="10" r="7.5" />}
      {icon === "ring" && <circle cx="10" cy="10" r="7.5" opacity=".26" />}
      {icon === "ring" || icon === "wrench" ? <path data-work-motion={animation} d="M10 2.5a7.5 7.5 0 0 1 7.5 7.5" /> : null}
      {icon !== "ring" && (
        <path
          d={paths[icon]}
          transform={icon === "wrench" ? "translate(4 4) scale(.62)" : undefined}
          data-work-motion={icon === "search" ? animation : undefined}
        />
      )}
      {icon === "tray" && <path data-work-motion={animation} d="M10 4v9m-4-4 4 4 4-4" />}
      {icon === "terminal" && <path data-work-motion={animation} d="M11 15h6" />}
    </svg>
  )
}

export function WorkStatusPill({ status, striped, compact, count }: Props & { compact?: boolean; count?: number }) {
  const { t } = useT("common")
  const Chip = compact ? Badge : Pill
  return (
    <Chip tone={status.tone} data-work-tone={status.tone}>
      <span className="inline-flex items-center gap-1.5 align-middle">
        <WorkStatusIcon status={status} striped={striped} />
        {t(status.labelKey)}
        {count != null && status.key !== "restricted" && <span className="tabular-nums">{count}</span>}
      </span>
    </Chip>
  )
}

function solid(status: WorkStatus) {
  return `var(--color-${status.tone})`
}

export function WorkStatusAttention({ status }: Props) {
  const { t } = useT("common")
  return status.attention ? <Badge tone="warning">{t("work_status.attention")}</Badge> : null
}

export function WorkStatusDot({ status }: Props) {
  return <span aria-hidden="true" className="inline-block size-2 rounded-full" style={{ backgroundColor: solid(status) }} />
}

export function WorkStatusStripe({ status }: Props) {
  return (
    <span
      aria-hidden="true"
      className="absolute inset-y-0 start-0 w-[4px]"
      style={{ backgroundColor: solid(status) }}
      data-work-motion={status.key === "landing" ? "fade" : undefined}
    />
  )
}

type ProgressProps = { counts: Partial<Record<JobStage, number>>; total: number; restricted?: boolean }

export function WorkStatusProgress({ counts, total, restricted }: ProgressProps) {
  const { t } = useT("common")
  if (restricted) return <span>{t("work_status.restricted")}</span>
  const segments = Object.entries(counts).flatMap(([state, count]) =>
    Number.isSafeInteger(count) && count > 0 ? [{ status: resolveJobStatus({ state }), count }] : []
  )
  const sum = segments.reduce((n, segment) => n + segment.count, 0)
  const denominator = Math.max(sum, Number.isSafeInteger(total) ? total : 0)
  if (!denominator) return <span>{t("work_status.empty")}</span>
  if (denominator > sum) {
    const pending = segments.find((segment) => segment.status.key === "pending")
    if (pending) pending.count += denominator - sum
    else segments.push({ status: resolveJobStatus({ state: "pending" }), count: denominator - sum })
  }
  const intensities = segments.map(({ status }, i) => {
    const ordinal = segments.slice(0, i).filter((other) => other.status.tone === status.tone).length
    return 1 - ordinal * 0.09
  })
  const labels = segments.map(({ status, count }) => t("work_status.count", { stage: t(status.labelKey), count, total: denominator }))
  return (
    <details className="work-progress">
      <summary className="cursor-pointer list-none rounded py-2" aria-label={labels.join(", ")}>
        <span className="flex h-2 overflow-hidden rounded-full bg-surface" aria-hidden="true">
          {segments.map(({ status, count }, i) => (
            <span
              key={i}
              className="border-s border-surface first:border-0"
              style={{
                width: `${(100 * count) / denominator}%`,
                backgroundColor: solid(status),
                opacity: intensities[i]
              }}
            />
          ))}
        </span>
        <span aria-hidden="true" className="work-progress-labels flex-wrap gap-x-3 gap-y-1 pt-2 text-xs text-text-primary">
          {labels.map((label, i) => (
            <span key={i}>
              <WorkStatusDot status={segments[i].status} /> {label}
            </span>
          ))}
        </span>
      </summary>
    </details>
  )
}
