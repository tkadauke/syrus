import { Link, useLocation, useSearchParams } from "react-router-dom"
import { FilterBar, type FilterSchemaField } from "@app/components/FilterBar"
import { Card } from "@app/components/Card"
import { useT } from "@app/hooks/useT"

type Measure = { seconds: number | null; unknown: number }
type Stats = {
  name?: string | null
  incidents: number
  episodes: number
  recurrences: number
  impact: number | null
  detection: Measure
  mitigation: Measure
  recovery: Measure
}
type Duty = {
  display_id: string
  title: string
  level: string
  state: string
  window?: string
  action?: string
  job_id?: number
  owner_user_id?: number
  status?: string
  due_on?: string
}
export type Report = {
  filter: Record<string, unknown>
  counts: Record<string, number>
  group: string
  rows: Duty[]
  offset: number
  page_size: number
  impact: { total: Stats; months: Stats[]; levels: Stats[]; areas: Stats[] }
}

function Metrics({ row }: { row: Stats }) {
  const { t, i18n } = useT("incidents")
  function duration(seconds: number | null) {
    if (seconds == null) return t("unknownTime")
    const unit = seconds >= 3600 ? "hour" : seconds >= 60 ? "minute" : "second"
    return new Intl.NumberFormat(i18n.language, { style: "unit", unit, maximumFractionDigits: 2 }).format(
      seconds / (unit === "hour" ? 3600 : unit === "minute" ? 60 : 1)
    )
  }
  return (
    <div className="min-w-0 space-y-2 py-3 text-sm">
      <h3 className="font-semibold">{row.name === undefined ? t("report.total") : (row.name ?? t("unknownTime"))}</h3>
      <p>
        {t("report.incidents", { count: row.incidents })} · {t("report.episodes", { count: row.episodes })} ·{" "}
        {t("report.recurrences", { count: row.recurrences })}
      </p>
      <dl className="grid grid-cols-2 gap-3 sm:grid-cols-4">
        {(["impact", "detection", "mitigation", "recovery"] as const).map((key) => (
          <div key={key} className="min-w-0">
            <dt className="text-text-secondary">{t("report." + key)}</dt>
            <dd className="font-medium tabular-nums">{duration(key === "impact" ? row.impact : row[key].seconds)}</dd>
            {key !== "impact" && row[key].unknown > 0 && <dd className="text-xs">{t("report.missing", { n: row[key].unknown })}</dd>}
          </div>
        ))}
      </dl>
    </div>
  )
}

function DutyRow({ row, group }: { row: Duty; group: string }) {
  const { t } = useT("incidents")
  const suffix = row.status ? "?work=1#timeline" : group === "reviews" ? "?review=1#timeline" : row.action ? "#incident-decisions" : ""
  return (
    <li className="space-y-1 py-3 text-sm">
      <Link className="font-medium text-brand hover:underline" to={"/incidents/" + row.display_id + suffix}>
        {row.display_id} · {row.title}
      </Link>
      <p>{[row.level, t(row.state), row.action && t(row.action), row.window && new Date(row.window).toLocaleString()].filter(Boolean).join(" · ")}</p>
      {row.status && (
        <div className="flex flex-wrap gap-x-3 gap-y-1">
          {row.job_id && (
            <Link className="text-brand hover:underline" to={"/jobs/" + row.job_id}>
              JOB-{row.job_id}
            </Link>
          )}
          <span>{t("prevention." + row.status)}</span>
          <span>{row.owner_user_id ? t("human", { user: row.owner_user_id }) : t("prevention.unassigned")}</span>
          {row.due_on && (
            <span>
              {t("prevention.due")} · {row.due_on}
            </span>
          )}
        </div>
      )}
    </li>
  )
}

export function Dashboard({ data }: { data: Report }) {
  const { t } = useT("incidents")
  const { pathname, search } = useLocation()
  const [params] = useSearchParams()
  const mine = params.get("mine") === "1"
  const { group, counts, offset, page_size: size, impact } = data
  const page = offset / size + 1
  function link(changes: Record<string, string>) {
    const next = new URLSearchParams(params)
    next.delete("page")
    for (const [key, value] of Object.entries(changes)) next.set(key, value)
    return "?" + next
  }
  function choice(field: string, label: string, values: string[]): FilterSchemaField {
    return { field, label, bucket: "enum", operators: ["is"], values: values.map((value) => ({ value, label: field === "level" ? value : t(value) })) }
  }
  const schema: FilterSchemaField[] = [
    choice("level", t("fields.level"), ["L1", "L2", "L3", "L4"]),
    choice("state", t("report.state"), ["scheduled", "active", "mitigated", "resolved", "reviewed", "completed"]),
    { field: "area", label: t("report.areas"), bucket: "string", operators: ["contains"] },
    {
      field: "recurring",
      label: t("report.recurring"),
      bucket: "enum",
      operators: ["is"],
      values: ["true", "false"].map((value) => ({ value, label: t("report." + value) }))
    }
  ]
  return (
    <section className="mx-auto min-w-0 max-w-4xl space-y-4 p-4 [overflow-wrap:anywhere]">
      <Link to={{ pathname, search: params.get("list") ?? "" }} className="text-sm text-brand hover:underline">
        {t("title")}
      </Link>
      <h1 className="text-xl font-semibold">{t("report.title")}</h1>
      <nav className="flex flex-wrap gap-4 border-b border-border">
        {["all", "mine"].map((key) => (
          <Link
            key={key}
            to={link({ mine: key === "mine" ? "1" : "0" })}
            aria-current={mine === (key === "mine") ? "page" : undefined}
            className="pb-2 text-sm font-medium aria-[current=page]:border-b-2 aria-[current=page]:border-brand aria-[current=page]:text-brand"
          >
            {t("report." + key)}
          </Link>
        ))}
      </nav>
      <FilterBar pathname={pathname} search={search} filter={data.filter} filterSchema={schema} />
      <nav className="grid grid-cols-2 gap-2 sm:grid-cols-3">
        {Object.entries(counts).map(([key, count]) => (
          <Link
            key={key}
            to={link({ group: key })}
            aria-current={group === key ? "page" : undefined}
            className={`flex items-center justify-between gap-2 rounded-lg border p-3 text-sm ${group === key ? "border-brand text-brand" : "border-border hover:border-brand"}`}
          >
            {t("report." + key)} <strong className="text-lg tabular-nums">{count}</strong>
          </Link>
        ))}
      </nav>
      <Card>
        <h2 className="font-semibold">{t("report." + group)}</h2>
        {!data.rows.length && <p className="mt-2 text-sm text-text-secondary">{t("report.empty")}</p>}
        <ul className="divide-y divide-border">
          {data.rows.map((row, index) => (
            <DutyRow key={index} row={row} group={group} />
          ))}
        </ul>
        {(offset > 0 || counts[group] > size) && (
          <nav className="flex flex-wrap items-center justify-between gap-2 text-sm">
            {t("report.range", { first: data.rows.length ? offset + 1 : 0, last: data.rows.length ? offset + data.rows.length : 0, total: counts[group] })}
            <div className="flex gap-2">
              {[
                ["previous", page - 1, offset > 0],
                ["next", page + 1, offset + size < counts[group]]
              ].map(([key, target, enabled]) =>
                enabled ? (
                  <Link key={String(key)} className="rounded border border-border px-3 py-1" to={link({ page: String(target) })}>
                    {t("report." + key)}
                  </Link>
                ) : (
                  <span key={String(key)} className="rounded border border-border px-3 py-1 opacity-50">
                    {t("report." + key)}
                  </span>
                )
              )}
            </div>
          </nav>
        )}
      </Card>
      <Card>
        <h2 className="font-semibold">{t("report.trends")}</h2>
        <p className="mt-1 text-sm text-text-secondary">{t("report.hint")}</p>
        <Metrics row={impact.total} />
        {(["months", "levels", "areas"] as const).map(
          (key) =>
            impact[key].length > 0 && (
              <details key={key} className="border-t border-border py-2" open={key === "months"}>
                <summary className="cursor-pointer font-medium">{t("report." + key)}</summary>
                <div className="divide-y divide-border">
                  {impact[key].map((row) => (
                    <Metrics key={row.name ?? "unknown"} row={row} />
                  ))}
                </div>
              </details>
            )
        )}
      </Card>
    </section>
  )
}
