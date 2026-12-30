import type { ToolCardRenderer } from "@app/pluginToolCards"
import query from "./mysql_db_browser_execute_query"

// Query responses share the positional result contract. Catalog responses
// fall back to the standard structured tool result.
const postgresqlRead: ToolCardRenderer = { ...query, toolName: "postgresql_read" }
export default postgresqlRead
