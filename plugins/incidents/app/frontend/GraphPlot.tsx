import { useMemo, useState } from "react"
import { Select } from "@app/components/Select"
import { useT } from "@app/hooks/useT"
import type { Point, Series } from "./graphImport"

const colors = ["brand", "info", "warning", "danger", "text-primary", "text-secondary"]
// Semantic colors can coincide in a theme. Match each stroke to its legend even then.
const dashes = [undefined, "8 4", "2 4", "8 4 2 4", "4 4", "8 4 2 4 2 4"]
const joinPoint = {
  line: (x: number, y: number) => `L${x},${y}`,
  step: (x: number, y: number) => `H${x}V${y}`
}

export type Plot = keyof typeof joinPoint

type Inspection = {
  minutes: number
  hidden: number[]
  expanded: boolean
  setMinutes: (minutes: number) => void
  setHidden: (hidden: number[]) => void
}

type Props = { series: Series[]; plot: Plot; label: string; inspection?: Inspection }
const none: number[] = []

function tooltipPosition(percent: number) {
  const width = "12rem"
  const side = percent > 50 ? "right" : "left"
  const distance = Math.min(percent, 100 - percent)
  return { width, [side]: `clamp(0px, ${distance}% + 0.25rem, 100% - ${width})` }
}

export function GraphPlot({ series, plot, label, inspection }: Props) {
  const { t, i18n } = useT("incidents")
  const { minutes = 0, hidden = none } = inspection ?? {}
  const [cursor, setCursor] = useState<number>()
  const { times, start, end, lo, hi, x, paths } = useMemo(() => {
    const points = series.flatMap((line) => line.points)
    const stamps = points.map(([stamp]) => stamp)
    let start = Math.min(...stamps),
      end = Math.max(...stamps)
    const visible = series.filter((_, i) => !hidden.includes(i)).flatMap((line) => line.points)
    if (minutes) {
      const peak = visible.reduce((best, point) => ((point[1] ?? -Infinity) >= (best[1] ?? -Infinity) ? point : best))
      const length = Math.min(end - start, minutes * 60000)
      start = Math.max(start, Math.min(end - length, peak[0] - length / 2))
      end = start + length
    }
    const inRange = ([stamp]: Point) => stamp >= start && stamp <= end
    const samples = visible.filter(inRange).filter(([, v]) => v !== null)
    const times = [...new Set(samples.map(([stamp]) => stamp))].sort((a, b) => a - b)
    const values = samples.map(([, v]) => v ?? 0)
    const lo = Math.min(0, ...values),
      hi = Math.max(0, ...values)
    const x = (t: number) => (end === start ? 500 : ((t - start) / (end - start)) * 1000)
    const y = (v: number) => 200 - ((v - lo) / (hi - lo || 1)) * 200
    const paths = series.map((line) => {
      let path = "",
        area = "",
        connected = false
      const dots: string[] = []
      function finish() {
        if (connected) area += `V${y(0)}Z`
        connected = false
      }
      const windowPoints = line.points.filter(inRange)
      windowPoints.forEach(([t, v], index) => {
        if (v === null) {
          finish()
          return
        }
        const a = x(t),
          b = y(v)
        if (!connected) {
          path += `M${a},${b}`
          area += `M${a},${y(0)}V${b}`
          if (windowPoints[index + 1]?.[1] == null) dots.push(`M${a},${b}h0.01`)
        } else {
          const segment = joinPoint[plot](a, b)
          path += segment
          area += segment
        }
        connected = true
      })
      finish()
      return { path, area, dots: dots.join("") }
    })
    return { times, start, end, lo, hi, x, paths }
  }, [series, plot, minutes, hidden])
  const fmt = new Intl.NumberFormat(i18n.language, {
    maximumSignificantDigits: 4,
    notation: Math.max(hi, -lo) >= 1e6 || Math.max(hi, -lo) < 0.01 ? "scientific" : "standard"
  })
  const labels = [4, 3, 2, 1, 0].map((i) => fmt.format(lo + (hi - lo || 1) * (i / 4)))
  const date = (t: number) =>
    new Date(t)
      .toISOString()
      .replace("T", " ")
      .replace(/(\.000)?Z$/, "")
  const tick = (t: number) => (end - start >= 86400000 ? date(t).slice(5, 16) : date(t).slice(11, end - start >= 600000 ? 16 : end - start >= 10000 ? 19 : 23))
  const focus = cursor === undefined ? undefined : times[cursor]
  const ticks = start === end ? [start] : end - start >= 86400000 || end - start < 10000 ? [start, end] : [start, (start + end) / 2, end]
  return (
    <div className="space-y-3 text-xs">
      <div className="flex flex-wrap items-center gap-x-5 gap-y-1">
        {series.map((line, i) => (
          <button
            type="button"
            key={line.name}
            className="inline-flex min-w-0 items-center gap-2 text-left aria-pressed:opacity-100 opacity-50"
            aria-pressed={!hidden.includes(i)}
            disabled={!inspection || (!hidden.includes(i) && hidden.length === series.length - 1)}
            onClick={() => inspection?.setHidden(hidden.includes(i) ? hidden.filter((n) => n !== i) : [...hidden, i])}
          >
            <svg aria-hidden width="26" height="4" className="shrink-0">
              <path d="M1 2H25" stroke={`var(--color-${colors[i]})`} strokeWidth={2.25} strokeLinecap="round" strokeDasharray={dashes[i]} />
            </svg>
            {line.name}
          </button>
        ))}
        {inspection && (
          <Select
            fullWidth={false}
            className="ml-auto max-w-full"
            aria-label={t("graph.range")}
            value={minutes}
            onChange={(e) => inspection.setMinutes(Number(e.target.value))}
          >
            <option value={0}>{t("graph.full")}</option>
            {[30, 15, 5].map((duration) => (
              <option key={duration} value={duration}>
                {t("graph.peak", { minutes: duration })}
              </option>
            ))}
          </Select>
        )}
      </div>
      <div className="mt-6 grid grid-cols-[max-content_minmax(0,1fr)] gap-x-2 gap-y-3">
        <div className="flex flex-col items-end justify-between whitespace-nowrap text-text-secondary">
          {labels.map((label, i) => (
            <div key={i} className="h-0">
              <span className="block -translate-y-1/2">{label}</span>
            </div>
          ))}
        </div>
        <div
          className={inspection ? (inspection.expanded ? "relative h-[50dvh]" : "relative h-48") : "relative h-32"}
          role="img"
          aria-label={label}
          tabIndex={0}
          onPointerLeave={() => setCursor(undefined)}
          onBlur={() => setCursor(undefined)}
          onFocus={() => setCursor(0)}
          onKeyDown={(e) => {
            if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
              e.preventDefault()
              setCursor(Math.max(0, Math.min(times.length - 1, (cursor ?? 0) + (e.key === "ArrowLeft" ? -1 : 1))))
            }
          }}
          onPointerMove={(e) => {
            const box = e.currentTarget.getBoundingClientRect(),
              target = start + ((end - start) * (e.clientX - box.left)) / box.width
            setCursor(times.reduce((best, t, i) => (Math.abs(target - times[best]) > Math.abs(target - t) ? i : best), 0))
          }}
        >
          {labels.map((_, i) => (
            <div key={i} className="absolute w-full border-t border-border" style={{ top: `${i * 25}%` }} />
          ))}
          <svg className="absolute inset-0 h-full w-full overflow-visible" viewBox="0 0 1000 200" preserveAspectRatio="none">
            {series.map((line, i) => {
              if (hidden.includes(i)) return null
              const { path, area, dots } = paths[i]
              const color = `var(--color-${colors[i]})`
              return (
                <g key={line.name} aria-label={line.name} stroke={color} strokeLinecap="round" strokeLinejoin="round">
                  {i === 0 && <path d={area} stroke="none" fill={color} opacity={0.09} />}
                  <path d={path} strokeDasharray={dashes[i]} fill="none" strokeWidth={2.25} vectorEffect="non-scaling-stroke" />
                  <path d={dots} strokeWidth={6} vectorEffect="non-scaling-stroke" />
                </g>
              )
            })}
          </svg>
          {focus !== undefined && (
            <div className="pointer-events-none absolute inset-0">
              <div className="absolute inset-y-0 border-l border-dashed border-text-secondary" style={{ left: x(focus) / 10 + "%" }} />
              <div
                className="absolute top-0 max-w-full rounded border border-border bg-surface p-2 shadow [overflow-wrap:anywhere]"
                style={tooltipPosition(x(focus) / 10)}
              >
                <strong>{date(focus)} UTC</strong>
                {series.map((line, i) => {
                  const value = line.points.find(([t]) => t === focus)?.[1]
                  return (
                    !hidden.includes(i) &&
                    value != null && (
                      <div key={i}>
                        {line.name} ·{" "}
                        {value.toLocaleString(i18n.language, {
                          maximumSignificantDigits: 17,
                          notation: value !== 0 && Math.abs(value) < 0.000001 ? "scientific" : "standard"
                        })}{" "}
                        {line.unit}
                      </div>
                    )
                  )
                })}
              </div>
            </div>
          )}
        </div>
        <div className="col-start-2 flex justify-between text-text-secondary">
          {ticks.map((t, i) => (
            <span key={i}>{tick(t)}</span>
          ))}
        </div>
      </div>
    </div>
  )
}
