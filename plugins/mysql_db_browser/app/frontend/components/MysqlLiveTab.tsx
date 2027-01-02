import { type BrowserTarget } from "../api/browserTarget"
import { useQuery } from "@tanstack/react-query"
import { useState } from "react"
import { Surface, Text } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { errorMessage } from "@app/lib/errorMessage"
import { executeMysqlQuery } from "../api/mysqlQuery"
import { MysqlQueryResultPanel } from "./MysqlQueryResultPanel"

// Generalizes AdminMysql.tsx's process-list/global-status/statement-summary views
// (built for Syrus's own database) to any registered connection. Each is
// just a plain SELECT against a system table/schema the schema explorer
// already treats as browsable - so this is the Query tab with a canned
// statement and 30s auto-refresh, not bespoke controller/service code.
const CANNED_QUERIES = [
  {
    id: "process_list",
    labelKey: "live_process_list",
    sql: "SELECT ID, USER, HOST, DB, COMMAND, TIME, STATE, LEFT(INFO, 200) AS INFO FROM information_schema.PROCESSLIST ORDER BY TIME DESC"
  },
  {
    id: "global_status",
    labelKey: "live_global_status",
    sql: "SELECT VARIABLE_NAME, VARIABLE_VALUE FROM performance_schema.global_status ORDER BY VARIABLE_NAME"
  },
  {
    id: "statement_digests",
    labelKey: "live_statement_digests",
    sql: "SELECT SCHEMA_NAME, DIGEST_TEXT, COUNT_STAR, ROUND(SUM_TIMER_WAIT / 1000000000000, 6) AS total_seconds, ROUND(AVG_TIMER_WAIT / 1000000000000, 6) AS avg_seconds, SUM_ROWS_EXAMINED FROM performance_schema.events_statements_summary_by_digest ORDER BY SUM_TIMER_WAIT DESC LIMIT 50"
  }
] as const

export function MysqlLiveTab({ connectionId }: { connectionId: BrowserTarget }) {
  const { t } = useT("mysql_db_browser")
  const [selectedId, setSelectedId] = useState<(typeof CANNED_QUERIES)[number]["id"]>(CANNED_QUERIES[0].id)
  const canned = CANNED_QUERIES.find((query) => query.id === selectedId) ?? CANNED_QUERIES[0]
  const live = useQuery({
    queryKey: ["mysql_db_browser", "live", connectionId, selectedId],
    queryFn: () => executeMysqlQuery(connectionId, canned.sql),
    staleTime: 0,
    refetchInterval: 30_000
  })
  const statementSummariesUnavailable = selectedId === "statement_digests" && (live.isError || live.data?.available === false)

  return (
    <section aria-label={t("aria_live_tab")} className="flex h-full min-h-0 flex-col gap-3 overflow-y-auto">
      <div className="flex shrink-0 flex-wrap items-center justify-between gap-2">
        <div className="flex flex-wrap gap-2" role="tablist">
          {CANNED_QUERIES.map((query) => (
            <button
              aria-selected={query.id === selectedId}
              className={`rounded border px-3 py-1.5 text-sm font-medium ${
                query.id === selectedId
                  ? "border-brand bg-brand/10 text-brand dark:border-brand/70 dark:text-brand-emphasis"
                  : "border-gray-300 text-gray-700 hover:bg-gray-50 dark:border-gray-600 dark:text-gray-300 dark:hover:bg-gray-800"
              }`}
              key={query.id}
              onClick={() => setSelectedId(query.id)}
              role="tab"
              type="button"
            >
              {t(query.labelKey)}
            </button>
          ))}
        </div>
        <p className="text-xs text-gray-500 dark:text-gray-400">{t("live_auto_refresh")}</p>
      </div>

      {live.isPending ? <p className="text-sm text-gray-500 dark:text-gray-400">{t("query_running")}</p> : null}
      {statementSummariesUnavailable ? (
        <Surface variant="inset">
          <Text variant="heading-sm">{t("live_statement_digests_unavailable")}</Text>
          <Text className="mt-1" tone="muted">
            {t("live_statement_digests_unavailable_hint")}
          </Text>
        </Surface>
      ) : live.isError ? (
        <Text role="alert" tone="danger">
          {errorMessage(live.error, t("query_error_fallback"))}
        </Text>
      ) : null}
      {live.data && !statementSummariesUnavailable ? <MysqlQueryResultPanel result={live.data} /> : null}
    </section>
  )
}
