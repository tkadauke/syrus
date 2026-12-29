import { isPlainObject, type ToolCardExample, type ToolCardRenderer } from "@app/pluginToolCards"
import queryCard from "./mysql_db_browser_execute_query"
import schemasCard from "./mysql_db_browser_list_databases"
import tablesCard from "./mysql_db_browser_list_tables"
import detailCard from "./mysql_db_browser_describe_table"

const postgresCard: ToolCardRenderer = {
  toolName: "db_browser_postgresql_read",
  readOnly: true,
  argumentSummary: (input) => [input?.operation, input?.profile_id, input?.schema, input?.table].filter(Boolean).join(" · "),
  renderExpanded(context) {
    const result = context.parsedResult
    if (!isPlainObject(result)) return null
    if (Array.isArray(result.rows)) return queryCard.renderExpanded(context)
    if (Array.isArray(result.databases)) return schemasCard.renderExpanded(context)
    if (Array.isArray(result.tables)) return tablesCard.renderExpanded(context)
    if (result.table) return detailCard.renderExpanded(context)
    return null
  }
}

export default postgresCard

export const examples: ToolCardExample[] = [
  {
    id: "postgresql_read",
    label: "PostgreSQL SELECT",
    input: { operation: "query", profile_id: 7, sql: "SELECT 1" },
    parsedResult: { available: true, read_only: true, statement: "SELECT 1", columns: ["?column?"], rows: [["1"]], row_count: 1, duration_ms: 2 }
  }
]
