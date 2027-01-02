import { useState } from "react"
import { useLocation, useNavigate } from "react-router-dom"
import { useT } from "@app/hooks/useT"
import { routePrefix } from "@app/lib/routing"
import type { ReportAction } from "@app/lib/reportActions"
import { fetchJobTestResults, type JobTestRun, type JobTestResultsPayload } from "./api/jobTests"
import { Panel } from "./actions/report"

function describe(run: JobTestRun) {
  return [run.grader_name, "#" + run.run_id, run.head_sha].filter(Boolean).join(" · ")
}

export function ResultActions({ data }: { data: JobTestResultsPayload }) {
  const { t } = useT("test_insights")
  const location = useLocation()
  const navigate = useNavigate()
  const [detail, setDetail] = useState<{ title: string; runs: JobTestRun[]; comparison?: JobTestResultsPayload["comparison"] }>()
  const group = t("commands.test")
  const params = new URLSearchParams({ tab: "tests" })
  const current = new URLSearchParams(location.search)
  for (const key of ["search", "status", "suite", "page"]) if (current.has(key)) params.set(key, current.get(key)!)
  params.set("revision", data.revision)
  async function fresh(signal: AbortSignal, pair?: { base: JobTestRun; run: JobTestRun }) {
    const query = new URLSearchParams({ paginate_cases: "true", per_page: "50", revision: data.revision })
    for (const key of ["search", "status", "suite", "page"]) if (params.has(key)) query.set(key, params.get(key)!)
    if (pair) {
      query.set("baseline", String(pair.base.id))
      query.set("result", String(pair.run.id))
    }
    const result = await fetchJobTestResults(`/api/v1/app/jobs/${data.job_id}/test_results?${query}`, signal)
    signal.throwIfAborted()
    if (result.revision !== data.revision || result.job_id !== data.job_id) throw new Error("Stale results")
    return result
  }
  const cases = data.suites?.flatMap((s) => s.test_cases) ?? []
  const failures = cases.filter((c) => ["failed", "error"].includes(c.status))
  const pairs = data.test_runs.flatMap((run, index) =>
    [...(data.baselines ?? []), ...data.test_runs.slice(0, index)]
      .filter((base) => base.grader_name === run.grader_name && base.run_id !== run.run_id)
      .map((base) => ({ base, run }))
  )
  function compare(key: string, inventory: number, runtime: boolean): ReportAction {
    const title = t("commands." + key)
    const options = pairs
      .filter(({ base, run }) => !runtime || (base.duration_ms != null && run.duration_ms != null))
      .map(({ base, run }) => ({
        id: base.id + "-" + run.id,
        label: describe(base) + " → " + describe(run),
        run: async (signal: AbortSignal) => {
          const latest = await fresh(signal, { base, run })
          setDetail({ title, runs: [base, run], comparison: latest.comparison })
        }
      }))
    return {
      key,
      inventory,
      group: runtime ? t("commands.analytics") : group,
      label: title,
      flow: "picker",
      options,
      disabled: options.length ? undefined : t("commands.noPair")
    }
  }
  const items: ReportAction[] = [
    compare("runtime", 560, true),
    {
      key: "failed",
      inventory: 709,
      group,
      label: t("commands.failed"),
      flow: "picker",
      options: ["failed", "error"].map((status) => ({
        id: status,
        label: t("tests_status_" + status),
        run: async (signal) => {
          await fresh(signal)
          params.set("status", status)
          params.delete("page")
          navigate({ search: params.toString() })
        }
      }))
    },
    compare("compare", 710, false),
    {
      key: "inspect",
      inventory: 711,
      group,
      label: t("commands.inspect"),
      flow: "direct",
      run: async (signal) => {
        await fresh(signal)
        setDetail({ title: t("commands.inspect"), runs: data.test_runs })
      }
    }
  ]
  if (data.can_file) {
    const options = failures.flatMap((c) => {
      const run = data.test_runs.find((r) => r.id === c.test_run_id)
      if (!run) return []
      return [
        {
          id: String(c.id),
          label: [c.suite_name, c.name, describe(run)].join(" · "),
          run: async (signal: AbortSignal) => {
            const latest = await fresh(signal)
            if (
              !latest.can_file ||
              latest.repository_id !== data.repository_id ||
              !latest.suites?.some((s) =>
                s.test_cases.some(
                  (row) => row.id === c.id && row.test_run_id === run.id && row.status === c.status && row.name === c.name && row.suite_name === c.suite_name
                )
              )
            )
              return false
            const title = t("commands.fix", { id: c.id })
            const evidence = {
              name: c.name,
              suite: c.suite_name,
              file: c.file_path,
              grader: run.grader_name,
              run: run.run_id,
              head: run.head_sha,
              results: location.pathname + "?" + params
            }
            const prompt = [title, t("commands.reportData"), JSON.stringify(evidence)].join("\n\n")
            navigate(routePrefix(location.pathname) + "/jobs/new?repository_id=" + data.repository_id, {
              state: { directJobDraft: { repositoryId: data.repository_id, title, prompt } }
            })
          }
        }
      ]
    })
    items.push({
      key: "file",
      inventory: 714,
      group,
      label: t("commands.file"),
      flow: "picker",
      options,
      disabled: options.length ? undefined : t("commands.noFailure")
    })
  }
  return (
    <>
      <Panel
        id={String(data.job_id)}
        revision={JSON.stringify([data.revision, data.can_file, failures.map((c) => [c.id, c.status])])}
        items={items}
        title={t("commands.actions")}
        error={t("commands.error")}
      />
      {detail && (
        <section className="space-y-2 rounded border border-border p-3 text-sm">
          <button className="float-right text-brand" type="button" onClick={() => setDetail(undefined)}>
            {t("common:close")}
          </button>
          <h3 className="font-semibold">{detail.title}</h3>
          {detail.runs.map((r) => (
            <div key={r.id} className="break-words">
              <strong>{describe(r)}</strong>
              <p>
                {[
                  t("tests_passed_count", { count: r.passed_count }),
                  t("tests_failed_count", { count: r.failed_count }),
                  t("tests_error_count", { count: r.error_count }),
                  t("tests_skipped_count", { count: r.skipped_count }),
                  r.duration_ms != null && t("commands.duration", { ms: r.duration_ms })
                ]
                  .filter(Boolean)
                  .join(" · ")}
              </p>
            </div>
          ))}
          {detail.comparison && detail.runs.every((r) => r.duration_ms != null) && (
            <p>{t("commands.durationDelta", { ms: detail.runs[1].duration_ms! - detail.runs[0].duration_ms! })}</p>
          )}
          {detail.comparison?.map((row) => (
            <div key={row.id} className="break-words border-t border-border pt-2">
              <strong>
                {row.suite} · {row.name}
              </strong>
              <p>
                {[row.previous, row.latest]
                  .map((sample) =>
                    [t("tests_status_" + sample.status), sample.duration_ms != null ? t("commands.duration", { ms: sample.duration_ms }) : ""].join(" ")
                  )
                  .join(" → ")}
              </p>
            </div>
          ))}
        </section>
      )}
    </>
  )
}
