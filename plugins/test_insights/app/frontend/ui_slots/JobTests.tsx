import { ResultActions } from "../ResultActions"
import { ApiError } from "@app/api/client"
import { useQuery } from "@tanstack/react-query"
import { useMemo, useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { FilterBar, type FilterSchemaField } from "@app/components/FilterBar"
import { Notice, Section, SectionHeading, Text } from "@app/components/ui"
import { TonePill } from "@app/components/StatusPill"
import { useT } from "@app/hooks/useT"
import { buildFlatFilterLink } from "@app/lib/flatFilterLink"
import { fetchJobTestResults, type JobTestCase, type JobTestResultsPayload, type JobTestSuite } from "../api/jobTests"

const STATUSES: JobTestCase["status"][] = ["passed", "failed", "error", "skipped"]

function TestCaseRow({ testCase }: { testCase: JobTestCase }) {
  const { t } = useT("test_insights")
  const [expanded, setExpanded] = useState(false)
  const hasDetail = Boolean(testCase.failure_message || testCase.failure_backtrace || testCase.output) && ["failed", "error"].includes(testCase.status)
  return (
    <div>
      <div
        className={`flex min-w-0 items-start gap-2 px-4 py-2 text-sm ${testCase.status === "skipped" ? "text-gray-400 dark:text-gray-500" : "text-gray-800 dark:text-gray-200"}`}
      >
        <span aria-label={t(`tests_status_${testCase.status}`)} className={`mt-0.5 shrink-0 font-mono text-xs ${statusColor(testCase.status)}`}>
          {testCase.status === "passed" ? "✓" : testCase.status === "skipped" ? "−" : "✗"}
        </span>
        <span className="min-w-0 flex-1">
          <span className="block break-words">{testCase.name}</span>
          {testCase.file_path ? <span className="block truncate text-xs text-text-muted">{testCase.file_path}</span> : null}
        </span>
        <FlakinessBadge testCase={testCase} />
        {testCase.duration_ms != null ? <span className="shrink-0 text-xs text-text-muted">{formatTestDuration(testCase.duration_ms)}</span> : null}
        {hasDetail ? (
          <button aria-expanded={expanded} className="shrink-0 text-xs text-brand hover:underline" onClick={() => setExpanded((value) => !value)} type="button">
            {expanded ? t("tests_hide_detail") : t("tests_show_detail")}
          </button>
        ) : null}
      </div>
      {expanded && hasDetail ? (
        <div className="mx-4 mb-2 space-y-2 overflow-hidden rounded bg-gray-50 p-3 text-xs dark:bg-gray-800">
          <FailureBlock label={t("tests_failure_message")} value={testCase.failure_message} tone="text-red-700 dark:text-red-400" />
          <FailureBlock label={t("tests_failure_backtrace")} value={testCase.failure_backtrace} />
          <FailureBlock label={t("tests_output")} value={testCase.output} />
        </div>
      ) : null}
    </div>
  )
}

function FailureBlock({ label, tone = "text-gray-600 dark:text-gray-400", value }: { label: string; tone?: string; value: string | null }) {
  if (!value) return null
  return (
    <div>
      <p className="font-medium text-gray-700 dark:text-gray-300">{label}</p>
      <pre className={`mt-1 whitespace-pre-wrap break-words font-mono ${tone}`}>{value}</pre>
    </div>
  )
}

function SuiteGroup({ suite }: { suite: JobTestSuite }) {
  const { t } = useT("test_insights")
  const [expanded, setExpanded] = useState(true)
  return (
    <div className="border-t border-border first:border-t-0">
      <button
        aria-expanded={expanded}
        className="flex w-full min-w-0 flex-wrap items-center justify-between gap-2 px-4 py-3 text-left hover:bg-gray-50 dark:hover:bg-gray-800/50"
        onClick={() => setExpanded((value) => !value)}
        type="button"
      >
        <span className="min-w-0 break-words text-sm font-medium text-text">{suite.suite_name || t("tests_unnamed_suite")}</span>
        <span className="flex shrink-0 flex-wrap items-center justify-end gap-2 text-xs text-text-muted">
          <span>{t("tests_suite_visible", { visible: suite.visible_count, total: suite.total_count })}</span>
          {suite.visible_count < suite.total_count ? (
            <span className="rounded bg-gray-100 px-1.5 py-0.5 dark:bg-gray-800">{t("tests_suite_partial")}</span>
          ) : null}
          <span aria-hidden="true" className={`transition-transform ${expanded ? "rotate-90" : ""}`}>
            ›
          </span>
        </span>
      </button>
      {expanded ? (
        <div className="divide-y divide-gray-50 dark:divide-gray-800/50">
          {suite.test_cases.map((testCase) => (
            <TestCaseRow key={testCase.id} testCase={testCase} />
          ))}
        </div>
      ) : null}
    </div>
  )
}

function AggregateHeader({ payload }: { payload: JobTestResultsPayload }) {
  const { t } = useT("test_insights")
  return (
    <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">
      {payload.test_runs.map((testRun) => (
        <Section.Root className="p-4" key={testRun.id}>
          <div className="flex flex-wrap items-start justify-between gap-2">
            <SectionHeading>{testRun.grader_name}</SectionHeading>
            {testRun.duration_ms != null ? (
              <Text variant="caption" tone="muted">
                {formatTestDuration(testRun.duration_ms)}
              </Text>
            ) : null}
          </div>
          <div className="mt-3 flex flex-wrap gap-2 text-xs">
            <TonePill tone="green">{t("tests_passed_count", { count: testRun.passed_count })}</TonePill>
            {testRun.failed_count ? <TonePill tone="red">{t("tests_failed_count", { count: testRun.failed_count })}</TonePill> : null}
            {testRun.error_count ? <TonePill tone="red">{t("tests_error_count", { count: testRun.error_count })}</TonePill> : null}
            {testRun.skipped_count ? <TonePill tone="gray">{t("tests_skipped_count", { count: testRun.skipped_count })}</TonePill> : null}
            <TonePill tone="gray">{t("tests_total_count", { count: testRun.total_count })}</TonePill>
          </div>
        </Section.Root>
      ))}
    </div>
  )
}

function TestsPanel({ jobId }: { jobId: number }) {
  const { t } = useT("test_insights")
  const location = useLocation()
  const params = new URLSearchParams(location.search)
  const page = Math.max(Number(params.get("page")) || 1, 1)
  const requestParams = new URLSearchParams({ paginate_cases: "true", per_page: "50", page: String(page) })
  for (const key of ["search", "status", "suite", "revision"]) {
    const value = params.get(key)
    if (value) requestParams.set(key, value)
  }
  const query = useQuery({
    queryKey: ["jobs", String(jobId), "test_results", requestParams.toString()],
    queryFn: () => fetchJobTestResults(`/api/v1/app/jobs/${jobId}/test_results?${requestParams}`),
    ...(params.has("revision") ? { retry: false } : {}),
    placeholderData: (previous) => (previous?.job_id === jobId ? previous : undefined)
  })
  if (query.isPending) return <Notice>{t("common:loading")}</Notice>
  if (query.error instanceof ApiError && query.error.status === 409) {
    params.delete("revision")
    return (
      <Notice tone="danger">
        {t("commands.stale")}{" "}
        <Link className="underline" to={{ search: params.toString() }}>
          {t("commands.latest")}
        </Link>
      </Notice>
    )
  }
  if (query.isError || !query.data) return <Notice tone="danger">{t("tests_load_error")}</Notice>
  if (query.data.test_runs.length === 0) return <Notice>{t("tests_empty")}</Notice>
  return <TestBrowser data={query.data} isFetching={query.isFetching} location={location} />
}

function TestBrowser({ data, isFetching, location }: { data: JobTestResultsPayload; isFetching: boolean; location: ReturnType<typeof useLocation> }) {
  const { t } = useT("test_insights")
  const pagination = data.pagination!
  const first = pagination.filtered_total === 0 ? 0 : (pagination.page - 1) * pagination.per_page + 1
  const last = Math.min(pagination.page * pagination.per_page, pagination.filtered_total)
  const filterSchema = useMemo<FilterSchemaField[]>(
    () => [
      { field: "search", label: t("tests_filter_search"), bucket: "string", operators: ["contains"], values: [], free_text_search: true },
      {
        field: "status",
        label: t("tests_filter_status"),
        bucket: "enum",
        operators: ["is"],
        values: STATUSES.map((status) => ({ value: status, label: t(`tests_status_${status}`) }))
      },
      {
        field: "suite",
        label: t("tests_filter_suite"),
        bucket: "enum",
        operators: ["is"],
        values: (data.available_suites || []).map((suite) => ({ value: suite, label: suite }))
      }
    ],
    [data.available_suites, t]
  )
  const filter = {
    and: [
      data.filters?.search ? { field: "search", op: "contains", value: data.filters.search } : null,
      data.filters?.statuses[0] ? { field: "status", op: "is", value: data.filters.statuses[0] } : null,
      data.filters?.suite ? { field: "suite", op: "is", value: data.filters.suite } : null
    ].filter(Boolean)
  }
  const buildLink = useMemo(() => buildFlatFilterLink(["search", "status", "suite"], (next) => next.delete("page")), [])
  return (
    <div className="space-y-4">
      {!isFetching && data.revision && <ResultActions key={data.revision + location.search} data={data} />}
      <AggregateHeader payload={data} />
      <Section.Root className="p-0">
        <div className="space-y-3 p-4">
          <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
            <FilterBar
              buildLink={buildLink}
              className="min-w-0 flex-1 space-y-2"
              filter={filter}
              filterSchema={filterSchema}
              pathname={location.pathname}
              search={location.search}
            />
            {isFetching ? (
              <Text variant="caption" tone="muted">
                {t("tests_updating")}
              </Text>
            ) : null}
          </div>
          {pagination.total_pages <= 1 ? (
            <Text variant="caption" tone="muted">
              {t("tests_showing", { first, last, total: pagination.filtered_total })}
            </Text>
          ) : null}
        </div>
        {pagination.filtered_total === 0 ? (
          <Notice className="border-t border-border">{t("tests_filtered_empty")}</Notice>
        ) : (
          <div className="border-t border-border">
            {(data.suites || []).map((suite) => (
              <SuiteGroup key={suite.suite_name} suite={suite} />
            ))}
          </div>
        )}
        {pagination.total_pages > 1 ? (
          <Pagination
            first={first}
            last={last}
            location={location}
            page={pagination.page}
            total={pagination.filtered_total}
            totalPages={pagination.total_pages}
          />
        ) : null}
      </Section.Root>
    </div>
  )
}

function Pagination({
  first,
  last,
  location,
  page,
  total,
  totalPages
}: {
  first: number
  last: number
  location: ReturnType<typeof useLocation>
  page: number
  total: number
  totalPages: number
}) {
  const { t } = useT("test_insights")
  const href = (nextPage: number) => {
    const params = new URLSearchParams(location.search)
    if (nextPage === 1) params.delete("page")
    else params.set("page", String(nextPage))
    return `${location.pathname}${params.size ? `?${params}` : ""}`
  }
  const enabled = "rounded border border-gray-300 px-3 py-1 hover:bg-gray-50 dark:border-gray-700 dark:hover:bg-gray-800"
  const disabled = "rounded border border-gray-200 px-3 py-1 text-gray-300 dark:border-gray-800 dark:text-gray-700"
  return (
    <nav aria-label={t("tests_pagination_label")} className="flex items-center justify-between border-t border-border p-4 text-sm text-gray-600">
      <span>{t("tests_showing", { first, last, total })}</span>
      <span className="flex gap-2">
        {page > 1 ? (
          <Link className={enabled} to={href(page - 1)}>
            {t("tests_previous")}
          </Link>
        ) : (
          <span className={disabled}>{t("tests_previous")}</span>
        )}
        {page < totalPages ? (
          <Link className={enabled} to={href(page + 1)}>
            {t("tests_next")}
          </Link>
        ) : (
          <span className={disabled}>{t("tests_next")}</span>
        )}
      </span>
    </nav>
  )
}

function statusColor(status: JobTestCase["status"]) {
  if (status === "passed") return "text-emerald-600 dark:text-emerald-400"
  if (status === "skipped") return "text-gray-400 dark:text-gray-500"
  return "text-red-600 dark:text-red-400"
}

function FlakinessSparkline({ statuses }: { statuses: JobTestCase["status"][] }) {
  return (
    <span aria-hidden="true" className="inline-flex items-center gap-0.5">
      {statuses.map((status, index) => (
        <span
          className={`inline-block h-2 w-2 rounded-sm ${
            status === "passed"
              ? "bg-emerald-400 dark:bg-emerald-500"
              : status === "failed" || status === "error"
                ? "bg-red-400 dark:bg-red-500"
                : "bg-gray-300 dark:bg-gray-600"
          }`}
          key={index}
        />
      ))}
    </span>
  )
}

function FlakinessBadge({ testCase }: { testCase: JobTestCase }) {
  const { t } = useT("test_insights")
  if (
    testCase.flakiness_score == null ||
    testCase.flakiness_score <= 0 ||
    testCase.flakiness_score >= 1 ||
    testCase.flakiness_failed_count == null ||
    testCase.flakiness_total_count == null
  )
    return null
  const classes =
    "shrink-0 rounded border border-amber-300 bg-amber-50 px-1.5 py-0.5 text-xs font-medium text-amber-700 dark:border-amber-700 dark:bg-amber-950 dark:text-amber-300"
  return (
    <span className={classes} title={t("tests_flaky_tooltip", { failed: testCase.flakiness_failed_count, total: testCase.flakiness_total_count })}>
      {t("tests_flaky_label")}
      <span className="ml-1 font-normal opacity-75">
        {testCase.flakiness_failed_count}/{testCase.flakiness_total_count}
      </span>
      {testCase.flakiness_run_statuses && testCase.flakiness_run_statuses.length > 1 ? <FlakinessSparkline statuses={testCase.flakiness_run_statuses} /> : null}
    </span>
  )
}
function formatTestDuration(ms: number): string {
  if (ms < 1000) return `${ms}ms`
  if (ms < 60000) return `${(ms / 1000).toFixed(2)}s`
  return `${Math.floor(ms / 60000)}m ${Math.round((ms % 60000) / 1000)}s`
}

export default function JobTests({ job }: { job?: { id: number } }) {
  if (!job?.id) return null
  return <TestsPanel jobId={job.id} />
}
