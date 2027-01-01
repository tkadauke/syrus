import { useMemo, useState } from "react"
import { useT } from "@app/hooks/useT"
import type { Series } from "./graphImport"

const colors = ["brand", "info", "warning", "danger", "text-primary", "text-secondary"]
const joinPoint = {
  line: (x: number, y: number) => `L${x},${y}`,
  step: (x: number, y: number) => `H${x}V${y}`
}

export type Plot = keyof typeof joinPoint

export function GraphPlot({ series, plot, label, compact = false }: { series: Series[]; plot: Plot; label: string; compact?: boolean }) {
  const { i18n } = useT("incidents")
  const [hidden, setHidden] = useState<number[]>([])
  const [cursor, setCursor] = useState<number>()
  const { times, start, end, lo, hi, x, paths } = useMemo(() => {
    const times = [...new Set(series.flatMap((line) => line.points.map(([t]) => t)))].sort((a, b) => a - b)
    const start = times[0],
      end = times[times.length - 1]
    const values = series.flatMap((line) => line.points.flatMap(([, v]) => (v === null ? [] : [v])))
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
      line.points.forEach(([t, v], index) => {
        if (v === null) {
          finish()
          return
        }
        const a = x(t),
          b = y(v)
        if (!connected) {
          path += `M${a},${b}`
          area += `M${a},${y(0)}V${b}`
          if (line.points[index + 1]?.[1] == null) dots.push(`M${a},${b}h0.01`)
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
  }, [series, plot])
  const fmt = new Intl.NumberFormat(i18n.language, {
    maximumSignificantDigits: 4,
    notation: Math.max(hi, -lo) >= 1e6 || Math.max(hi, -lo) < 0.01 ? "scientific" : "standard"
  })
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
            disabled={compact || (!hidden.includes(i) && hidden.length === series.length - 1)}
            onClick={() => setHidden(hidden.includes(i) ? hidden.filter((n) => n !== i) : [...hidden, i])}
          >
            <span className="h-0.5 w-4 shrink-0 rounded" style={{ background: `var(--color-${colors[i]})` }} />
            {line.name}
          </button>
        ))}
      </div>
      <div
        className={compact ? "relative ml-11 mr-1 mt-5 h-32" : "relative ml-12 mr-2 mt-6 h-48"}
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
        {[0, 1, 2, 3, 4].map((i) => (
          <div key={i} className="absolute w-full border-t border-border" style={{ bottom: `${i * 25}%` }}>
            <span className="absolute right-full mr-2 whitespace-nowrap -translate-y-1/2 text-text-secondary">{fmt.format(lo + ((hi - lo || 1) * i) / 4)}</span>
          </div>
        ))}
        <svg className="absolute inset-0 h-full w-full overflow-visible" viewBox="0 0 1000 200" preserveAspectRatio="none">
          {series.map((line, i) => {
            if (hidden.includes(i)) return null
            const { path, area, dots } = paths[i]
            const color = `var(--color-${colors[i]})`
            return (
              <g key={line.name} stroke={color} strokeLinecap="round" strokeLinejoin="round">
                {i === 0 && <path d={area} stroke="none" fill={color} opacity={0.09} />}
                <path d={path} fill="none" strokeWidth={2.25} vectorEffect="non-scaling-stroke" />
                <path d={dots} strokeWidth={6} vectorEffect="non-scaling-stroke" />
              </g>
            )
          })}
        </svg>
        {focus !== undefined && (
          <div className="pointer-events-none absolute inset-y-0 border-l border-dashed border-text-secondary" style={{ left: x(focus) / 10 + "%" }}>
            <div className={"absolute top-0 w-max max-w-48 rounded border border-border bg-surface p-2 shadow " + (x(focus) > 500 ? "right-1" : "left-1")}>
              <strong>{date(focus)} UTC</strong>
              {series.map((line, i) => {
                const value = line.points.find(([t]) => t === focus)?.[1]
                return (
                  !hidden.includes(i) &&
                  value != null && (
                    <div key={i}>
                      {line.name} · {value.toLocaleString(i18n.language, { maximumSignificantDigits: 15 })} {line.unit}
                    </div>
                  )
                )
              })}
            </div>
          </div>
        )}
      </div>
      <div className="ml-11 flex justify-between text-text-secondary">
        {ticks.map((t, i) => (
          <span key={i}>{tick(t)}</span>
        ))}
      </div>
    </div>
  )
}
