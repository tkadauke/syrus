import { Input } from "@app/components/Input"
import { reportHandledError } from "@app/lib/handledErrorReporting"
import { useActionContext } from "@app/actions/ActionScope"
import { useLayoutEffect, useRef, useState, type ComponentType } from "react"
import { useNavigate } from "react-router-dom"
import { useT } from "@app/hooks/useT"
import { encodeFilterTree, filterTreeFromPayload, topFilterChildren } from "@app/components/filterBar/helpers"
import type { FilterChip } from "@app/components/filterBar/types"
import { formatCurrency } from "@app/lib/format"
import { Section, SectionHeading } from "@app/components/ui"
import { Panel } from "./actions/report"
import { fetchSpending, type SpendingPayload } from "./api/spending"

type Points = SpendingPayload["trend"]
function download(points: Points, format: string) {
  const rows = points.map(({ date, total_usd }) => ({ date, total_usd }))
  const csv = ["date,total_usd", ...rows.map((row) => [row.date, row.total_usd].join(","))].join("\r\n")
  const blob = new Blob([format === "csv" ? csv : JSON.stringify(rows)], { type: format === "csv" ? "text/csv" : "application/json" })
  const link = document.createElement("a")
  link.href = URL.createObjectURL(blob)
  link.download = "spending." + format
  link.click()
  setTimeout(() => URL.revokeObjectURL(link.href), 1000)
}

type TrendProps = {
  payload: SpendingPayload
  pathname: string
  search: string
  Chart: ComponentType<{ points: Points }>
}
export function SpendingTrend(props: TrendProps) {
  const scope = useActionContext()?.snapshot()
  const { payload, pathname, search } = props
  if (scope && (scope.account !== payload.scope.user_id || !scope.plugins.includes("spending_insights"))) return null
  const revision = JSON.stringify([
    scope?.account,
    scope?.accessVersion,
    pathname,
    search,
    payload.scope,
    payload.filters,
    payload.filter,
    payload.trend,
    payload.breakdowns.repositories
  ])
  return <ScopedTrend key={revision} {...props} revision={revision} />
}

function ScopedTrend({ payload, pathname, search, Chart, revision }: TrendProps & { revision: string }) {
  const { t } = useT("spending")
  const navigate = useNavigate()
  const [comparison, setComparison] = useState<Points>()
  const [mode, setMode] = useState<"range" | "compare">()
  const pending = useRef<AbortController | null>(null)
  useLayoutEffect(() => () => pending.current?.abort(), [])
  const [error, setError] = useState(false)
  const group = t("commands.analytics")
  const tree = filterTreeFromPayload(payload.filter)
  const days = Number(new URLSearchParams(search).get("zoom"))
  const zoomed = [7, 30].includes(days) && days < payload.trend.length
  const points = zoomed ? payload.trend.slice(-days) : payload.trend
  const repositories = payload.breakdowns.repositories.filter((row) => row.id !== "other")
  function url(chip?: FilterChip, zoom?: number) {
    const children = topFilterChildren(tree).filter((node) => !chip || !("field" in node) || node.field !== chip.field)
    const query = new URLSearchParams({ q: encodeFilterTree({ and: chip ? [...children, chip] : children }) })
    if (zoom) query.set("zoom", String(zoom))
    return pathname + "?" + query + "#daily-spending"
  }
  function range(start: string, end: string) {
    return url({ field: "created_at", op: "between", value: [start, end] })
  }
  async function compare(start: string, end: string, signal?: AbortSignal) {
    const result = await fetchSpending(range(start, end).slice(pathname.length).split("#")[0], signal)
    if (
      signal?.aborted ||
      result.scope.user_id !== payload.scope.user_id ||
      result.scope.admin !== payload.scope.admin ||
      result.filters.start_date !== start ||
      result.filters.end_date !== end
    )
      return false
    setComparison(result.trend)
    return true
  }
  const shift = (date: string, days: number) => new Date(Date.parse(date) + days * 86400000).toISOString().slice(0, 10)
  const end = payload.filters.end_date
  const first = points[0]?.date
  const sum = (rows: Points) =>
    formatCurrency(
      rows.reduce((acc, p) => acc + p.total_usd, 0),
      2
    )
  const empty = points.length ? undefined : t("no_spending")
  return (
    <Section.Root aria-label={t("trend_aria")}>
      <div id="daily-spending" className="mb-3 flex flex-wrap items-center justify-between gap-3">
        <SectionHeading>{t("trend")}</SectionHeading>
        <span className="text-sm text-text-muted">{t("trend_days", { count: points.length })}</span>
        <Panel
          id="daily-spending"
          revision={revision}
          title={t("commands.actions")}
          error={t("commands.error")}
          items={[
            {
              key: "range",
              inventory: 554,
              group,
              label: t("commands.range"),
              flow: "picker",
              options: [
                ...[7, 30, 90].map((n) => ({ id: String(n), label: t("trend_days", { count: n }), run: () => navigate(range(shift(end, 1 - n), end)) })),
                { id: "custom", label: t("commands.custom"), run: () => setMode("range") }
              ]
            },
            {
              key: "compare",
              inventory: 555,
              group,
              label: t("commands.compare"),
              flow: "picker",
              disabled: empty,
              options: [
                { id: "previous", label: t("commands.previous"), run: (signal) => compare(shift(first, -points.length), shift(first, -1), signal) },
                { id: "custom", label: t("commands.custom"), run: () => setMode("compare") }
              ]
            },
            {
              key: "repository",
              inventory: 556,
              group,
              label: t("commands.repository"),
              flow: "picker",
              disabled: repositories.length ? undefined : t("empty_repository"),
              options: repositories.map((row) => ({
                id: String(row.id),
                label: row.label,
                run: () => navigate(url({ field: "repository_id", op: "is", value: row.id }))
              }))
            },
            {
              key: "export",
              inventory: 557,
              group,
              label: t("commands.export"),
              flow: "picker",
              disabled: empty,
              options: ["csv", "json"].map((format) => ({ id: format, label: format.toUpperCase(), run: () => download(points, format) }))
            },
            {
              key: "copy",
              inventory: 558,
              group,
              label: t("commands.copy"),
              flow: "direct",
              disabled: typeof navigator.clipboard?.writeText === "function" ? undefined : t("commands.noClipboard"),
              run: () => navigator.clipboard.writeText(new URL(url(undefined, zoomed ? days : undefined), window.location.origin).href)
            },
            {
              key: "reset",
              inventory: 559,
              group,
              label: t("commands.reset"),
              flow: "direct",
              disabled: zoomed ? undefined : t("commands.full"),
              run: () => navigate(url())
            }
          ]}
        />
      </div>
      {mode && (
        <form
          className="flex flex-wrap items-center gap-2 py-2"
          onSubmit={async (e) => {
            e.preventDefault()
            const form = new FormData(e.currentTarget)
            const start = String(form.get("start")),
              finish = String(form.get("end"))
            if (start > finish) {
              setError(true)
              return
            }
            if (mode === "range") {
              navigate(range(start, finish))
              return
            }
            pending.current?.abort()
            const controller = new AbortController()
            pending.current = controller
            try {
              const ok = await compare(start, finish, controller.signal)
              if (controller.signal.aborted) return
              if (ok) {
                setMode(undefined)
                setError(false)
              } else setError(true)
            } catch (cause) {
              if (controller.signal.aborted) return
              reportHandledError(cause, { surface: "spending", operation: "compare", stage: "request", recoverability: "retryable" })
              setError(true)
            }
          }}
        >
          <label>
            {t("commands.start")} <Input required type="date" name="start" defaultValue={payload.filters.start_date} />
          </label>
          <label>
            {t("commands.end")} <Input required type="date" name="end" defaultValue={end} />
          </label>
          <button className="text-brand" type="submit">
            {t("commands." + mode)}
          </button>
          <button
            type="button"
            onClick={() => {
              pending.current?.abort()
              setMode(undefined)
              setError(false)
            }}
          >
            {t("common:cancel")}
          </button>
          {error && <p role="alert">{t("commands.error")}</p>}
        </form>
      )}
      <div className="flex gap-3 text-xs text-brand">
        {[7, 30]
          .filter((n) => n < payload.trend.length)
          .map((n) => (
            <button key={n} type="button" aria-pressed={zoomed && days === n} onClick={() => navigate(url(undefined, n))}>
              {t("trend_days", { count: n })}
            </button>
          ))}
        {zoomed && (
          <button type="button" onClick={() => navigate(url())}>
            {t("commands.reset")}
          </button>
        )}
      </div>
      <Chart points={points} />
      {comparison && (
        <div className="mt-3 border-t border-border pt-3 text-sm">
          <button className="float-right text-brand" type="button" onClick={() => setComparison(undefined)}>
            {t("common:close")}
          </button>
          {[points, comparison].map((rows, i) => (
            <p key={i}>
              {rows[0]?.date} – {rows.at(-1)?.date} · {sum(rows)}
            </p>
          ))}
          <Chart points={comparison} />
        </div>
      )}
    </Section.Root>
  )
}
