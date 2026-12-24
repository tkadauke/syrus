import { useT } from "@app/hooks/useT"
import type { StepDurationPoint } from "../api/monitors"
import { formatDuration } from "./format"

type Series = { step_id: string; points: StepDurationPoint[] }

const WIDTH = 320
const HEIGHT = 72
const PAD = 6

function SeriesChart({ series }: { series: Series }) {
  const { t } = useT("monitors")
  const durations = series.points.map((point) => point.duration_ms)
  const max = Math.max(...durations, 1)
  const step = series.points.length > 1 ? (WIDTH - PAD * 2) / (series.points.length - 1) : 0
  const x = (index: number) => (series.points.length > 1 ? PAD + index * step : WIDTH / 2)
  const y = (value: number) => HEIGHT - PAD - (value / max) * (HEIGHT - PAD * 2)
  const line = series.points.map((point, index) => `${x(index).toFixed(1)},${y(point.duration_ms).toFixed(1)}`).join(" ")
  const latest = series.points[series.points.length - 1]

  return (
    <figure className="rounded-[var(--radius-panel)] border border-border bg-surface p-3" data-step-id={series.step_id}>
      <figcaption className="mb-1 flex flex-wrap items-baseline justify-between gap-2 text-xs">
        <span className="font-mono text-sm text-text-primary">{series.step_id}</span>
        <span className="text-text-muted">{t("duration_latest_max", { latest: formatDuration(latest.duration_ms), max: formatDuration(max) })}</span>
      </figcaption>
      <svg
        aria-label={t("duration_chart_label", { step: series.step_id, count: series.points.length })}
        className="w-full text-text-muted"
        data-testid="step-duration-chart"
        role="img"
        viewBox={`0 0 ${WIDTH} ${HEIGHT}`}
      >
        {series.points.length > 1 ? <polyline fill="none" points={line} stroke="currentColor" strokeLinejoin="round" strokeWidth={1.5} /> : null}
        {series.points.map((point, index) => (
          <circle
            className={point.outcome === "passed" ? "fill-success" : "fill-danger"}
            cx={x(index)}
            cy={y(point.duration_ms)}
            data-outcome={point.outcome}
            key={point.run_id}
            r={2.5}
          >
            <title>{`#${point.run_id} · ${formatDuration(point.duration_ms)} · ${t(`outcome_${point.outcome}`)}`}</title>
          </circle>
        ))}
      </svg>
    </figure>
  )
}

// Duration of each step over the runs of the history, one small chart per
// step so every scale is its own. A dot is red when the step did not pass.
export function StepDurationChart({ series }: { series: Series[] }) {
  const { t } = useT("monitors")
  const plotted = series.filter((entry) => entry.points.length > 0)

  if (plotted.length === 0) return <p className="text-sm text-text-muted">{t("durations_empty")}</p>

  return (
    <div aria-label={t("durations_aria")} className="grid gap-3 sm:grid-cols-2" role="group">
      {plotted.map((entry) => (
        <SeriesChart key={entry.step_id} series={entry} />
      ))}
    </div>
  )
}
