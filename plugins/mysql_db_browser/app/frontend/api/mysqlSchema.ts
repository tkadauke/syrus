import { type BrowserTarget, schemaPath } from "./browserTarget"
import { getJson } from "@app/api/client"

export type MysqlDatabaseRow = {
  name: string
  system_schema: boolean
  default_character_set: string | null
  default_collation: string | null
}

export type MysqlDatabasesResponse = {
  available: boolean
  generated_at: string
  databases: MysqlDatabaseRow[]
}

export type MysqlTableSummary = {
  name: string
  type: string | null
  engine: string | null
  approximate_row_count: number | null
  data_length_bytes: number | null
  index_length_bytes: number | null
}

export type MysqlTablesSection =
  | { available: true; generated_at: string; database: string; system_schema: boolean; truncated: boolean; tables: MysqlTableSummary[] }
  | { available: false; error: { class: string; message: string; hint?: string } }

export type MysqlTableInfo = {
  type: string | null
  engine: string | null
  approximate_row_count: number | null
  data_length_bytes: number | null
  index_length_bytes: number | null
  auto_increment: number | null
  created_at: string | null
  updated_at: string | null
  collation: string | null
  comment: string | null
}

export type MysqlColumn = {
  name: string
  column_type: string
  data_type: string
  nullable: boolean
  key: string | null
  default: string | null
  extra: string | null
  character_max_length: number | null
  numeric_precision: number | null
  numeric_scale: number | null
  comment: string | null
}

export type MysqlIndex = {
  name: string
  unique: boolean
  type: string | null
  columns: string[]
}

// Symmetric either direction: from_table/from_column is the FK-holding
// side, to_table/to_column is what it references. For the table this was
// fetched for, "outgoing" rows have from_table === table; "incoming" rows
// have to_table === table - the query builder's join step uses whichever
// side isn't the currently selected table as the join target.
export type MysqlForeignKey = {
  constraint_name: string
  direction: "outgoing" | "incoming"
  from_table: string
  from_column: string
  to_table: string
  to_column: string
}

export type MysqlSection<TRow> =
  { available: true; truncated: boolean; rows: TRow[] } | { available: false; error: { class: string; message: string; hint?: string } }

export type MysqlTableDetailResponse = {
  database: string
  table: string
  system_schema: boolean
  generated_at: string
  info: ({ available: true } & MysqlTableInfo) | { available: false; error: { class: string; message: string; hint?: string } }
  columns: MysqlSection<MysqlColumn>
  indexes: MysqlSection<MysqlIndex>
  foreign_keys: MysqlSection<MysqlForeignKey>
}

export function fetchMysqlDatabases(connectionId: BrowserTarget) {
  return getJson<MysqlDatabasesResponse>(schemaPath(connectionId))
}

export function fetchMysqlTables(connectionId: BrowserTarget, database: string) {
  return getJson<MysqlTablesSection>(schemaPath(connectionId, `/${encodeURIComponent(database)}/tables`))
}

export function fetchMysqlTableDetail(connectionId: BrowserTarget, database: string, table: string, sections?: string[]) {
  const search = new URLSearchParams()
  if (sections?.length) search.set("sections", sections.join(","))
  return getJson<MysqlTableDetailResponse>(schemaPath(connectionId, `/${encodeURIComponent(database)}/tables/${encodeURIComponent(table)}`, search))
}
