import { extent, nearest, peakRange, strokePoints, type Marker, type Milestone, type WindowRange } from "./graphData"
import { useMarkers } from "./GraphMarkers"
import { useMemo, useState, type PointerEvent } from "react"
import { DataTable } from "@app/components/ui"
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

export type Plot = keyof typeof joinPoint | "scatter" | "bar"

type Inspection = {
  range?: WindowRange
  minutes: number
  hidden: number[]
  expanded: boolean
  setMinutes: (minutes: number) => void
  setHidden: (hidden: number[]) => void
}

type Props = { markers?: (Marker | Milestone)[]; series: Series[]; plot: Plot; label: string; inspection?: Inspection }
const none: number[] = []

function tooltipPosition(percent: number) {
  const width = "12rem"
  const side = percent > 50 ? "right" : "left"
  const distance = Math.min(percent, 100 - percent)
  return { width, [side]: `clamp(0px, ${distance}% + 0.25rem, 100% - ${width})` }
}

export function GraphPlot({ markers = [], series, plot, label, inspection }: Props) {
  const { t, i18n } = useT("incidents")
  const { minutes = 0, hidden = none } = inspection ?? {}
  const [cursor, setCursor] = useState<number>()
  const range = inspection?.range
  const valuesByLine = useMemo(() => series.map((line) => new Map(line.points)), [series])
  const { times, start, end, lo, hi, x, paths } = useMemo(() => {
    const { start, end } = range ?? peakRange(series, hidden, minutes, extent(series))
    const visible = series.filter((_, i) => !hidden.includes(i)).flatMap((line) => line.points)
    const inRange = ([stamp]: Point) => stamp >= start && stamp <= end
    const samples = visible.filter(inRange).filter(([, v]) => v !== null)
    const times = [...new Set(samples.map(([stamp]) => stamp))].sort((a, b) => a - b)
    const values = samples.map(([, v]) => v ?? 0)
    const lo = Math.min(0, ...values),
      hi = Math.max(0, ...values)
    const x = (t: number) => (end === start ? 500 : ((t - start) / (end - start)) * 1000)
    const y = (v: number) => 200 - ((v - lo) / (hi - lo || 1)) * 200
    const count = series.length - hidden.length
    const barWidths = new Map<number, number>()
    if (plot === "bar")
      times.forEach((time, i) => {
        const prev = i ? x(time) - x(times[i - 1]) : 60
        const next = i + 1 < times.length ? x(times[i + 1]) - x(time) : 60
        barWidths.set(time, (Math.min(60, prev, next) * 0.8) / count)
      })
    const paths = series.map((line, i) => {
      if (hidden.includes(i)) return { path: "", area: "", dots: "" }
      const points = line.points.filter(inRange)
      if (plot === "scatter") return { path: "", area: "", dots: points.map(([t, v]) => (v === null ? "" : `M${x(t)},${y(v)}h0.01`)).join("") }
      if (plot === "bar") {
        const offset = i - hidden.filter((n) => n < i).length - count / 2
        const bars = points.map(([t, v]) => {
          if (v === null) return ""
          const width = barWidths.get(t)!
          const half = (width * count) / 2
          const center = Math.max(half, Math.min(1000 - half, x(t)))
          return `M${center + offset * width},${y(0)}V${y(v)}h${width * 0.9}V${y(0)}Z`
        })
        return { path: "", area: bars.join(""), dots: "" }
      }
      let path = "",
        area = "",
        connected = false
      const dots: string[] = []
      function finish() {
        if (connected) area += `V${y(0)}Z`
        connected = false
      }
      const windowPoints = strokePoints(points, x)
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
  }, [series, plot, minutes, hidden, range])
  const annotations = useMarkers(markers, { start, end })
  function inspect(e: PointerEvent<HTMLDivElement>) {
    const box = e.currentTarget.getBoundingClientRect()
    setCursor(nearest(times, start + ((end - start) * (e.clientX - box.left)) / box.width))
  }
  const [table, setTable] = useState(false)
  const allTimes = useMemo(
    () => (table ? [...new Set(series.flatMap((line) => line.points.map(([stamp]) => stamp)))].sort((a, b) => a - b) : []),
    [table, series]
  )
  const [page, setPage] = useState(0)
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
  const divisions = start === end ? 0 : end - start >= 86400000 || end - start < 10000 ? 1 : end - start >= 600000 ? 6 : 2
  const ticks = Array.from({ length: divisions + 1 }, (_, i) => start + ((end - start) * i) / (divisions || 1))
  return (
    <div className="space-y-3 text-xs [overflow-wrap:anywhere]">
      <div className="flex flex-wrap items-center gap-x-2 gap-y-1 sm:gap-x-4">
        {series.map((line, i) => (
          <button
            type="button"
            key={line.name}
            className="inline-flex min-w-0 items-center gap-1 text-left aria-pressed:opacity-100 opacity-50"
            aria-pressed={!hidden.includes(i)}
            disabled={!inspection || (!hidden.includes(i) && hidden.length === series.length - 1)}
            onClick={() => inspection?.setHidden(hidden.includes(i) ? hidden.filter((n) => n !== i) : [...hidden, i])}
          >
            <svg aria-hidden width="16" height="4" viewBox="0 0 26 4" className="shrink-0">
              <path d="M1 2H25" stroke={`var(--color-${colors[i]})`} strokeWidth={2.25} strokeLinecap="round" strokeDasharray={dashes[i]} />
            </svg>
            <span className="min-w-0">{line.name}</span>
          </button>
        ))}
        {inspection && (
          <Select
            fullWidth={false}
            className="ml-auto max-w-full h-8! px-1! text-xs! sm:px-2!"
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
      <div className={`${annotations.length ? "mt-9" : "mt-6"} grid grid-cols-[max-content_minmax(0,1fr)] gap-x-2 gap-y-3`}>
        <div className="flex flex-col items-end justify-between whitespace-nowrap text-text-secondary">
          {labels.map((label, i) => (
            <div key={i} className="h-0">
              <span className="block -translate-y-1/2">{label}</span>
            </div>
          ))}
        </div>
        <div
          className={inspection ? (inspection.expanded ? "relative h-[50dvh] touch-pan-y" : "relative h-36 sm:h-[168px] touch-pan-y") : "relative h-32"}
          role="img"
          aria-label={label}
          tabIndex={0}
          aria-description={t("graph.keys")}
          onPointerLeave={(e) => {
            if (e.pointerType === "mouse") setCursor(undefined)
          }}
          onPointerDown={(e) => {
            e.currentTarget.focus({ preventScroll: true })
            inspect(e)
          }}
          onBlur={() => setCursor(undefined)}
          onFocus={() => setCursor(0)}
          onKeyDown={(e) => {
            if (e.key === "Home" || e.key === "End") {
              e.preventDefault()
              setCursor(e.key === "Home" ? 0 : times.length - 1)
            }
            if (e.key === "Escape") setCursor(undefined)
            if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
              e.preventDefault()
              setCursor(Math.max(0, Math.min(times.length - 1, (cursor ?? 0) + (e.key === "ArrowLeft" ? -1 : 1))))
            }
          }}
          onPointerMove={inspect}
        >
          {annotations.map(({ stamp, finish, description, pending, color }, i) => {
            const left = x(Math.max(start, stamp)) / 10
            return (
              <div
                key={i}
                title={description}
                className={`absolute inset-y-0 ${color} ${stamp >= start ? (pending ? "border-l-2 border-dotted" : "border-l border-dashed") : ""}`}
                style={{ left: left + "%", width: x(Math.min(end, finish)) / 10 - left + "%" }}
              >
                <div className="h-full bg-current opacity-10" />
              </div>
            )
          })}
          {annotations.map(({ stamp, description, label, color, pending }, i) => {
            const left = x(Math.max(start, stamp)) / 10
            if (i && left - x(Math.max(start, annotations[i - 1].stamp)) / 10 < 25) return null
            return (
              <span
                key={i}
                title={description}
                className={`absolute -top-5 truncate ${color} ${pending ? "italic" : ""}`}
                style={{
                  left: left > 75 ? undefined : left + "%",
                  right: left > 75 ? 100 - left + "%" : undefined,
                  maxWidth: annotations.length === 1 ? "75%" : "25%"
                }}
              >
                {label} · {tick(stamp)}
              </span>
            )
          })}
          {!times.length && <span className="absolute inset-0 grid place-items-center">{t("graph.noSamples")}</span>}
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
                  {(plot === "bar" || i === 0) && <path d={area} stroke="none" fill={color} opacity={plot === "bar" ? 0.85 : 0.09} />}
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
                className="absolute top-0 z-10 max-w-full rounded border border-border bg-surface p-2 shadow [overflow-wrap:anywhere]"
                style={tooltipPosition(x(focus) / 10)}
              >
                <strong>{date(focus)} UTC</strong>
                {series.map((line, i) => {
                  const value = valuesByLine[i].get(focus)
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
            <span key={i} className={divisions === 6 && i % 3 ? "hidden lg:inline" : undefined}>
              {tick(t)}
            </span>
          ))}
        </div>
      </div>
      <div className="sr-only" aria-live="polite">
        {focus !== undefined &&
          [
            date(focus) + " UTC",
            ...series.map((line, i) =>
              !hidden.includes(i) && valuesByLine[i].get(focus) != null ? line.name + " " + valuesByLine[i].get(focus) + " " + line.unit : ""
            )
          ].join(" ")}
      </div>
      {inspection && (
        <div className="flex flex-wrap gap-x-4 text-text-secondary">
          {!!annotations.length && (
            <details className="min-w-0">
              <summary className="cursor-pointer">
                {t("graph.overlays")} ({annotations.length})
              </summary>
              {annotations.map((a, i) => (
                <p className="my-1" key={i}>
                  {a.description}
                </p>
              ))}
            </details>
          )}
          <button
            type="button"
            aria-expanded={table}
            onClick={() => {
              setTable(!table)
              setPage(0)
            }}
          >
            {t("graph.data")}
          </button>
        </div>
      )}
      {table && (
        <div className="overflow-auto">
          <DataTable.Root density="compact">
            <caption>
              {label} · UTC · {series[0].unit}
            </caption>
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("graph.time")}</DataTable.HeadCell>
                {series.map((line) => (
                  <DataTable.HeadCell key={line.name}>{line.name}</DataTable.HeadCell>
                ))}
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {allTimes.slice(page * 50, page * 50 + 50).map((time) => (
                <DataTable.Row key={time}>
                  <DataTable.HeadCell scope="row">{date(time)}</DataTable.HeadCell>
                  {valuesByLine.map((map, i) => (
                    <DataTable.Cell align="right" key={i}>
                      {map.has(time) ? (map.get(time) ?? "—") : "N/A"}
                    </DataTable.Cell>
                  ))}
                </DataTable.Row>
              ))}
            </DataTable.Body>
          </DataTable.Root>
          <button type="button" aria-label={t("graph.prev")} className="p-2" disabled={!page} onClick={() => setPage(page - 1)}>
            ←
          </button>
          {page + 1}
          <button type="button" aria-label={t("graph.next")} className="p-2" disabled={(page + 1) * 50 >= allTimes.length} onClick={() => setPage(page + 1)}>
            →
          </button>
        </div>
      )}
    </div>
  )
}
