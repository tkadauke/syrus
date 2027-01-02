import { deleteJson, getJson, patchJson, postJson } from "@app/api/client"

type ProfileSettings = {
  engine?: "mysql" | "postgresql"
  default_schema?: string | null
  search_path?: string[] | null
  tls_mode?: "verify_full" | null
}

export type MysqlConnectionRow = ProfileSettings & {
  id: number
  label: string
  host: string
  port: number
  username: string
  default_database: string | null
  agentic_access_enabled: boolean
  allow_writes: boolean
  has_password: boolean
  credential_scope_type: CredentialScopeType | null
  credential_scope_id: number | null
  legacy_credentials: boolean
  created_at: string
  updated_at: string
}

export type MysqlConnectionInput = ProfileSettings & {
  label: string
  host: string
  port: number
  username: string
  default_database: string
  agentic_access_enabled: boolean
  allow_writes: boolean
  password?: string
  credential_scope_type: CredentialScopeType
  credential_scope_id?: number
}

export type CredentialScopeType = "user" | "repository" | "team" | "instance"
export type CredentialScopeOption = { value: CredentialScopeType; label: string }
export type CredentialScopeTarget = { id: number; label: string; detail?: string | null }
export type CredentialScopeOptions = {
  scopes: CredentialScopeOption[]
  users: CredentialScopeTarget[]
  repositories: CredentialScopeTarget[]
  teams: CredentialScopeTarget[]
}

export type MysqlConnectionTestResult = {
  success: boolean
  error?: string
}

export async function fetchMysqlConnections() {
  const data = await getJson<{ mysql_connections: MysqlConnectionRow[]; postgresql_connections?: MysqlConnectionRow[] }>("/api/v1/app/admin/mysql_connections")
  return { mysql_connections: [...data.mysql_connections, ...(data.postgresql_connections ?? [])] }
}

export function fetchCredentialScopeOptions() {
  return getJson<{ credential_scope_options: CredentialScopeOptions }>("/api/v1/app/admin/mysql_connections/credential_scope_options")
}

export function createMysqlConnection(values: MysqlConnectionInput) {
  return postJson<{ mysql_connection: MysqlConnectionRow }>("/api/v1/app/admin/mysql_connections", { mysql_connection: values })
}

export function updateMysqlConnection(id: number, values: Partial<MysqlConnectionInput>, revision?: string) {
  return patchJson<{ mysql_connection: MysqlConnectionRow }>(`/api/v1/app/admin/mysql_connections/${id}`, { mysql_connection: values, revision })
}

export function deleteMysqlConnection({ id, engine }: MysqlConnectionRow, revision?: string) {
  const params = new URLSearchParams()
  if (engine === "postgresql") params.set("engine", engine)
  if (revision) params.set("revision", revision)
  return deleteJson<void>(`/api/v1/app/admin/mysql_connections/${id}${params.size ? "?" + params : ""}`)
}

export function testDraftMysqlConnection(values: MysqlConnectionInput) {
  return postJson<MysqlConnectionTestResult>("/api/v1/app/admin/mysql_connections/test", { mysql_connection: values })
}

export function testMysqlConnection(
  { id, engine }: Pick<MysqlConnectionRow, "id" | "engine">,
  password?: string,
  review?: { account: number; revision: string }
) {
  return postJson<MysqlConnectionTestResult>(
    `/api/v1/app/admin/mysql_connections/${id}/test`,
    engine || password ? { mysql_connection: { engine, password }, ...review } : undefined
  )
}
