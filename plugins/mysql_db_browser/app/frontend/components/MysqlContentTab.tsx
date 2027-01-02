import { type BrowserTarget, profileId } from "../api/browserTarget"
import { keepPreviousData, useQuery } from "@tanstack/react-query"
import { useState } from "react"
import { useLocation } from "react-router-dom"
import { useT } from "@app/hooks/useT"
import { errorMessage } from "@app/lib/errorMessage"
import { FilterBar } from "@app/components/FilterBar"
import { fetchMysqlTableContent } from "../api/mysqlQuery"
import { MysqlResultsGrid, type MysqlGridSort } from "./MysqlResultsGrid"
import { MysqlQueryErrorPanel } from "./MysqlQueryResultPanel"

const PER_PAGE = 50

// Grid-first default view for a selected table. Filtering reuses FilterBar
// verbatim (URL-driven `q` param, like every other FilterBar consumer);
// the filterSchema it renders from comes straight from the content
// response, which derives it from the table's introspected columns
// (MysqlDbBrowser::FilterSchemaBuilder) - no bespoke filter-chip UI here.
export function MysqlContentTab({ connectionId, database, table }: { connectionId: BrowserTarget; database: string; table: string }) {
  const { t } = useT("mysql_db_browser")
  const location = useLocation()
  const [sort, setSort] = useState<MysqlGridSort | null>(null)
  const [offsets, setOffsets] = useState([0])
  const page = offsets.length
  const offset = offsets[page - 1]
  const filterQ = new URLSearchParams(location.search).get("q") ?? undefined

  const content = useQuery({
    queryKey: ["mysql_db_browser", "content", connectionId, database, table, filterQ, sort?.column, sort?.direction, page, offset],
    queryFn: () =>
      fetchMysqlTableContent(connectionId, database, table, {
        q: filterQ,
        sort_by: sort?.column,
        sort_dir: sort?.direction,
        page,
        offset,
        per_page: PER_PAGE
      }),
    placeholderData: keepPreviousData
  })

  const nextOffset = content.isPlaceholderData ? undefined : content.data?.next_offset

  function onSort(column: string) {
    setOffsets([0])
    setSort((current) => (current?.column === column ? { column, direction: current.direction === "asc" ? "desc" : "asc" } : { column, direction: "asc" }))
  }

  return (
    <section aria-label={t("aria_content_tab")} className="flex h-full min-h-0 flex-col gap-3 overflow-y-auto p-4">
      <FilterBar
        filter={content.data?.filter ?? null}
        filterSchema={content.data?.filter_schema ?? []}
        onFilterApplied={() => setOffsets([0])}
        pathname={location.pathname}
        search={location.search}
      />

      {content.isPending ? <p className="text-sm text-gray-500 dark:text-gray-400">{t("content_loading")}</p> : null}
      {content.isError ? (
        <p className="text-sm text-red-700 dark:text-red-300" role="alert">
          {errorMessage(content.error, t("content_error_fallback"))}
        </p>
      ) : null}
      {content.data && !content.data.available ? <MysqlQueryErrorPanel error={content.data.error} /> : null}
      {content.data?.available ? (
        <>
          {content.data.truncated && !content.data.rows.length ? <p role="alert">{t("content_row_too_large")}</p> : null}
          <MysqlResultsGrid
            columns={content.data.columns}
            onSort={onSort}
            rows={content.data.rows}
            sort={sort}
            storageKey={`syrus.mysql_db_browser.content.${profileId(connectionId)}.${database}.${table}.columns`}
          />
          <div className="flex shrink-0 items-center justify-between text-sm text-gray-600 dark:text-gray-400">
            <span>{t("content_page", { page })}</span>
            <div className="flex gap-2">
              <button
                className={`rounded border px-3 py-1 ${page <= 1 ? "border-gray-200 text-gray-300 dark:border-gray-800 dark:text-gray-700" : "border-gray-300 hover:bg-gray-50 dark:border-gray-600 dark:hover:bg-gray-800"}`}
                disabled={page <= 1}
                onClick={() => setOffsets((current) => current.slice(0, -1))}
                type="button"
              >
                {t("content_prev")}
              </button>
              <button
                className={`rounded border px-3 py-1 ${nextOffset === undefined ? "border-gray-200 text-gray-300 dark:border-gray-800 dark:text-gray-700" : "border-gray-300 hover:bg-gray-50 dark:border-gray-600 dark:hover:bg-gray-800"}`}
                disabled={nextOffset === undefined}
                onClick={() => nextOffset !== undefined && setOffsets([...offsets, nextOffset])}
                type="button"
              >
                {t("content_next")}
              </button>
            </div>
          </div>
        </>
      ) : null}
    </section>
  )
}
