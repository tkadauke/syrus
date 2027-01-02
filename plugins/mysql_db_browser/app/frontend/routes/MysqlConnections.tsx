import { type BrowserTarget, type ReviewedProfile, profileId } from "../api/browserTarget"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useMemo, useState, type FormEvent, type ReactNode } from "react"
import { useActionPublisher } from "@app/pluginSdk"
import { useLocation, useNavigate } from "react-router-dom"
import { FilterBar, type FilterChip, type FilterNode, type FilterSchemaField, type FilterTree } from "@app/components/FilterBar"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useConfirm } from "@app/hooks/useConfirm"
import { NoticeToast } from "@app/components/NoticeToast"
import { CopyableSlug } from "@app/components/CopyableSlug"
import { CloseIcon } from "@app/components/CloseIcon"
import { Modal } from "@app/components/Modal"
import { AdminEventLogTable, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import { Button, DataTable, DescriptionList, Form, Page } from "@app/components/ui"
import { errorMessage } from "@app/lib/errorMessage"
import {
  createMysqlConnection,
  deleteMysqlConnection,
  fetchCredentialScopeOptions,
  fetchMysqlConnections,
  testDraftMysqlConnection,
  testMysqlConnection,
  updateMysqlConnection,
  type MysqlConnectionInput,
  type MysqlConnectionRow,
  type MysqlConnectionTestResult,
  type CredentialScopeOptions
} from "../api/mysqlConnections"
import {
  fetchMysqlDatabases,
  fetchMysqlTableDetail,
  fetchMysqlTables,
  type MysqlColumn,
  type MysqlForeignKey,
  type MysqlIndex,
  type MysqlSection,
  type MysqlTableDetailResponse
} from "../api/mysqlSchema"
import { MysqlContentTab } from "../components/MysqlContentTab"
import { MysqlQueryTab } from "../components/MysqlQueryTab"
import { MysqlLiveTab } from "../components/MysqlLiveTab"
import { MysqlQueryBuilderTab } from "../components/MysqlQueryBuilderTab"

const queryKey = ["mysql_db_browser", "connections"] as const

const EMPTY_FORM: MysqlConnectionInput = {
  label: "",
  host: "",
  port: 3306,
  username: "",
  default_database: "",
  agentic_access_enabled: false,
  allow_writes: false,
  password: "",
  credential_scope_type: "user"
}

const engines = {
  mysql: { label: "MySQL", port: 3306, protocols: ["mysql:", "mysql2:"] },
  postgresql: { label: "PostgreSQL", port: 5432, protocols: ["postgres:", "postgresql:"] }
} as const

function engineName(connection: MysqlConnectionRow) {
  return engines[connection.engine ?? "mysql"].label
}
type BrowseSelection = { database: string; table: string; tab: "content" | "structure" | "builder" }
type BrowseDeepLink = { connectionId: number; selection: BrowseSelection | null }
type FormTarget = "create" | MysqlConnectionRow
type ParsedConnectionUrl = Pick<MysqlConnectionInput, "default_database" | "host" | "label" | "password" | "port" | "username">

function safeDecodeURIComponent(value: string): string | null {
  try {
    return decodeURIComponent(value)
  } catch {
    return null
  }
}

function parseConnectionUrl(value: string, engine: keyof typeof engines): ParsedConnectionUrl | null {
  let url: URL
  try {
    url = new URL(value.trim())
  } catch {
    return null
  }

  if (!engines[engine].protocols.some((protocol) => protocol === url.protocol)) return null
  if (!url.hostname) return null

  const port = url.port ? Number(url.port) : engines[engine].port
  if (!Number.isInteger(port) || port < 1 || port > 65535) return null

  const defaultDatabase = safeDecodeURIComponent(url.pathname.replace(/^\/+/, ""))
  const username = safeDecodeURIComponent(url.username)
  const password = url.password ? safeDecodeURIComponent(url.password) : ""
  if (defaultDatabase === null || username === null || password === null) return null

  return {
    label: defaultDatabase || url.hostname,
    host: url.hostname,
    port,
    username,
    password,
    default_database: defaultDatabase
  }
}

export function MysqlConnections() {
  const { t } = useT("mysql_db_browser")
  const location = useLocation()
  const navigate = useNavigate()
  usePageTitle(t("heading"))
  const [notice, setNotice] = useState<string | null>(null)
  const [target, setTarget] = useState<BrowserTarget | null>(null)
  const [formTarget, setFormTarget] = useState<FormTarget | null>(null)
  const connections = useQuery({
    queryKey,
    queryFn: fetchMysqlConnections
  })
  const scopeOptions = useQuery({
    queryKey: ["mysql_db_browser", "credential_scope_options"],
    queryFn: fetchCredentialScopeOptions,
    enabled: formTarget !== null
  })
  const deepLink = useMemo(() => browseSelectionFromSearch(location.search), [location.search])

  const review = typeof target === "object" ? target : null
  const browseId = target === null ? deepLink?.connectionId : profileId(target)
  const profile = connections.data?.mysql_connections.find((candidate) => candidate.id === browseId)
  const stale = review && (!profile || profile.updated_at !== review.revision || (profile.engine ?? "mysql") !== review.engine)
  const browsing = stale ? undefined : profile

  const [schemaAction, setSchemaAction] = useState<string | null>(null)
  const [removal, setRemoval] = useState<MysqlConnectionRow | null>(null)
  const queryClient = useQueryClient()
  const remove = useMutation({
    mutationFn: (row: MysqlConnectionRow) => deleteMysqlConnection(row, row.updated_at),
    onSuccess: (_, row) => {
      setRemoval(null)
      setNotice(t("deleted_notice", { label: row.label }))
      void queryClient.invalidateQueries({ queryKey })
    }
  })
  useActionPublisher({
    current: browsing ? { type: browsing.engine ?? "mysql", id: String(browsing.id), revision: browsing.updated_at } : undefined,
    focus: formTarget || removal ? { type: "connection_form", id: "modal", revision: "1" } : undefined
  })
  useEffect(() => {
    const params = new URLSearchParams(location.hash.slice(1))
    const action = params.get("action")
    if (!action || !connections.data || connections.isFetching) return
    const row = connections.data.mysql_connections.find(
      (c) => String(c.id) === params.get("id") && (c.engine ?? "mysql") === params.get("engine") && c.updated_at === params.get("revision")
    )
    navigate(location.pathname, { replace: true })
    if (action === "create") {
      setTarget(null)
      setFormTarget("create")
      return
    }
    if (!row) {
      setTarget(null)
      setNotice(t("actions.stale"))
      return
    }
    if (action === "edit" || action === "remove") {
      setTarget(null)
      if (action === "edit") setFormTarget(row)
      else {
        remove.reset()
        setRemoval(row)
      }
    } else if (["choose_database", "choose_table", "build", "execute"].includes(action)) {
      setTarget({ id: row.id, revision: row.updated_at, engine: row.engine ?? "mysql" })
      setSchemaAction(action)
    }
  }, [connections.data, connections.isFetching, location.hash, location.pathname, navigate, t, remove.reset])

  if (browsing) {
    return (
      <Page.Root aria-label={t("aria_page")} className="flex h-full flex-col overflow-hidden" gutter="responsive" size="wide">
        <SchemaBrowser
          key={browsing.id}
          review={review}
          connection={browsing}
          action={schemaAction}
          onActionHandled={setSchemaAction}
          initialSelection={deepLink?.connectionId === browsing.id ? deepLink.selection : null}
          onBack={() => {
            setTarget(null)
            if (deepLink) navigate(location.pathname, { replace: true })
          }}
        />
      </Page.Root>
    )
  }

  return (
    <Page.Root aria-label={t("aria_page")} className="flex h-full flex-col overflow-hidden" gutter="responsive" size="wide">
      <Page.Header>
        <Page.HeadingGroup>
          <Page.Title>{t("heading")}</Page.Title>
          <Page.Description>{t("description")}</Page.Description>
        </Page.HeadingGroup>
        <Button onClick={() => setFormTarget("create")} type="button" variant="primary">
          {t("add_button")}
        </Button>
      </Page.Header>

      {stale && <Panel tone="error">{t("actions.stale")}</Panel>}
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />

      {connections.isPending ? <Panel>{t("loading")}</Panel> : null}
      {connections.isError ? <Panel tone="error">{errorMessage(connections.error, t("error_loading"))}</Panel> : null}
      {connections.isSuccess ? (
        <ConnectionsTable
          connections={connections.data.mysql_connections}
          onBrowse={(connection) => setTarget(connection.id)}
          onEdit={(connection) => setFormTarget(connection)}
          onNotice={setNotice}
        />
      ) : null}

      {removal && (
        <Modal open labelledBy="remove-connection" onClose={() => setRemoval(null)} className="w-full max-w-md space-y-4 rounded-lg bg-surface p-5 shadow-xl">
          <h2 id="remove-connection">{t("confirm_delete", { label: removal.label })}</h2>
          {remove.isError && <Panel tone="error">{errorMessage(remove.error, t("delete_error_fallback"))}</Panel>}
          <div className="flex justify-end gap-2">
            <Button variant="secondary" onClick={() => setRemoval(null)}>
              {t("cancel_button")}
            </Button>
            <Button variant="danger" disabled={remove.isPending} onClick={() => remove.mutate(removal)}>
              {t("delete_button")}
            </Button>
          </div>
        </Modal>
      )}
      {formTarget ? (
        <ConnectionFormModal
          connection={formTarget === "create" ? null : formTarget}
          scopeOptions={scopeOptions.data?.credential_scope_options}
          onClose={() => setFormTarget(null)}
          onNotice={setNotice}
        />
      ) : null}
    </Page.Root>
  )
}

function browseSelectionFromSearch(search: string): BrowseDeepLink | null {
  const params = new URLSearchParams(search)
  const connectionId = Number(params.get("connection_id"))
  const database = params.get("schema") ?? params.get("database")
  const table = params.get("table")
  const tab = params.get("tab")

  if (!Number.isInteger(connectionId) || connectionId < 1) return null

  return {
    connectionId,
    selection: database && table ? { database, table, tab: tab === "structure" || tab === "builder" ? tab : "content" } : null
  }
}

function ConnectionFormModal({
  connection,
  onClose,
  onNotice,
  scopeOptions
}: {
  connection: MysqlConnectionRow | null
  onClose: () => void
  onNotice: (message: string | null) => void
  scopeOptions?: CredentialScopeOptions
}) {
  const { t } = useT("mysql_db_browser")
  const queryClient = useQueryClient()
  const isEdit = connection !== null
  const [values, setValues] = useState<MysqlConnectionInput>(() =>
    connection
      ? {
          engine: connection.engine,
          default_schema: connection.default_schema,
          search_path: connection.search_path,
          tls_mode: connection.tls_mode,
          label: connection.label,
          host: connection.host,
          port: connection.port,
          username: connection.username,
          default_database: connection.default_database || "",
          agentic_access_enabled: connection.agentic_access_enabled,
          allow_writes: connection.allow_writes,
          password: "",
          credential_scope_type: connection.credential_scope_type || "user",
          credential_scope_id: connection.credential_scope_id || undefined
        }
      : EMPTY_FORM
  )
  const [revision, setRevision] = useState(0)
  const serverChanged = connection && (connection.host !== values.host || connection.port !== values.port)
  const targetChanged =
    connection &&
    (["host", "port", "username", "default_database", "default_schema", "search_path"] as const).some(
      (key) => JSON.stringify(connection[key] ?? "") !== JSON.stringify(values[key] ?? "")
    )
  const save = useMutation({
    gcTime: 0,
    mutationFn: () => (connection ? updateMysqlConnection(connection.id, values, connection.updated_at) : createMysqlConnection(values)),
    onSuccess: (payload) => {
      void queryClient.invalidateQueries({ queryKey })
      onNotice(isEdit ? t("updated_notice", { label: payload.mysql_connection.label }) : t("created_notice", { label: payload.mysql_connection.label }))
      onClose()
    }
  })

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    onNotice(null)
    save.mutate()
  }

  const idPrefix = connection ? `edit-connection-${connection.id}` : "new-connection"
  const titleId = "mysql-connection-form-title"

  return (
    <Modal
      className="max-h-[90dvh] overflow-y-auto w-full max-w-2xl rounded border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-950 p-5 shadow-xl"
      labelledBy={titleId}
      onClose={onClose}
      open
    >
      <form onSubmit={submit}>
        <div className="flex items-start justify-between gap-4">
          <h2 className="text-sm font-semibold text-gray-900 dark:text-gray-100" id={titleId}>
            {isEdit ? t("edit_heading") : t("add_heading")}
          </h2>
          <Button aria-label={t("close_button")} onClick={onClose} size="icon" type="button" variant="secondary">
            <CloseIcon className="h-4 w-4" />
          </Button>
        </div>
        <div className="mt-3 space-y-3">
          {connection && <ConnectionId id={connection.id} />}
          <ConnectionFieldsGrid
            idPrefix={idPrefix}
            onChange={(next) => {
              setValues(next)
              setRevision((n) => n + 1)
            }}
            passwordHint={targetChanged ? t("test_changes") : isEdit ? t("field_password_hint_edit") : undefined}
            engineLocked={isEdit}
            passwordRequired={!isEdit || Boolean(serverChanged && connection?.has_password)}
            values={values}
            scopeOptions={scopeOptions}
          />
          <Form.Actions align="start" className="pt-0">
            <Button disabled={save.isPending} type="submit" variant="primary">
              {save.isPending ? (isEdit ? t("saving") : t("creating")) : isEdit ? t("save_button") : t("create_button")}
            </Button>
            <Button onClick={onClose} type="button" variant="secondary">
              {t("cancel_button")}
            </Button>
            <TestButton
              key={revision}
              onTest={() => (connection && !targetChanged ? testMysqlConnection(connection, values.password || undefined) : testDraftMysqlConnection(values))}
            />
          </Form.Actions>
        </div>
        {save.isError ? (
          <p className="mt-3 text-sm text-danger-text" role="alert">
            {errorMessage(save.error, isEdit ? t("update_error_fallback") : t("create_error_fallback"))}
          </p>
        ) : null}
      </form>
    </Modal>
  )
}

function ConnectionsTable({
  connections,
  onBrowse,
  onEdit,
  onNotice
}: {
  connections: MysqlConnectionRow[]
  onBrowse: (connection: MysqlConnectionRow) => void
  onEdit: (connection: MysqlConnectionRow) => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("mysql_db_browser")
  const location = useLocation()
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)
  const filterSchema = connectionFilterSchema(t)
  const filterTree = filterTreeFromSearch(location.search)
  const filteredConnections = useMemo(
    () => connections.filter((connection) => connectionMatchesFilterTree(connection, filterTree, t)),
    [connections, filterTree, t]
  )
  const countMeta =
    connections.length === 0
      ? t("empty")
      : connections.length === filteredConnections.length
        ? t("table_count", { count: connections.length })
        : t("table_filtered_count", { shown: filteredConnections.length, total: connections.length })

  if (!isDesktop) {
    return (
      <div className="space-y-3">
        <FilterBar filter={filterTree} filterSchema={filterSchema} pathname={location.pathname} search={location.search} />
        <section className="rounded border border-gray-200 bg-white dark:border-gray-800 dark:bg-gray-950">
          {filteredConnections.length === 0 ? (
            <p className="px-4 py-6 text-center text-sm text-gray-500 dark:text-gray-400">{t("empty")}</p>
          ) : (
            <div className="divide-y divide-gray-100 dark:divide-gray-900">
              {filteredConnections.map((connection) => (
                <MobileConnectionCard
                  connection={connection}
                  key={connection.id}
                  onBrowse={() => onBrowse(connection)}
                  onEdit={() => onEdit(connection)}
                  onNotice={onNotice}
                />
              ))}
            </div>
          )}
        </section>
      </div>
    )
  }

  return (
    <div className="space-y-3">
      <FilterBar filter={filterTree} filterSchema={filterSchema} pathname={location.pathname} search={location.search} />
      <AdminEventLogTable
        columns={connectionColumns({ onBrowse, onEdit, onNotice, t })}
        defaultSort={{ column: "label", direction: "asc" }}
        getRowKey={(connection) => connection.id}
        localSort
        panel={{ summary: t("heading"), meta: countMeta }}
        rows={filteredConnections}
        storageKey="syrus.admin.mysql_connections.columns"
      />
    </div>
  )
}

function connectionFilterSchema(t: ReturnType<typeof useT>["t"]): FilterSchemaField[] {
  return [
    {
      field: "query",
      label: t("connection_filter_query"),
      bucket: "text",
      operators: ["contains"],
      free_text_search: true,
      expansions: { placeholder: t("connection_filter_placeholder") }
    },
    { field: "label", label: t("col_label"), bucket: "text", operators: ["contains", "is", "is_not"] },
    { field: "host", label: t("col_host"), bucket: "text", operators: ["contains", "is", "is_not"] },
    { field: "port", label: t("field_port"), bucket: "number", operators: ["is", "gt", "lt", "gte", "lte"] },
    { field: "username", label: t("col_username"), bucket: "text", operators: ["contains", "is", "is_not"] },
    { field: "default_database", label: t("col_default_database"), bucket: "text", operators: ["contains", "is", "is_not", "is_set", "is_unset"] },
    {
      field: "agentic_access_enabled",
      label: t("col_agentic_access"),
      bucket: "text",
      operators: ["is"],
      values: [
        { value: "true", label: t("agentic_enabled") },
        { value: "false", label: t("agentic_disabled") }
      ]
    },
    {
      field: "allow_writes",
      label: t("col_allow_writes"),
      bucket: "text",
      operators: ["is"],
      values: [
        { value: "true", label: t("allow_writes_enabled") },
        { value: "false", label: t("allow_writes_disabled") }
      ]
    },
    {
      field: "has_password",
      label: t("col_password"),
      bucket: "text",
      operators: ["is"],
      values: [
        { value: "true", label: t("has_password_yes") },
        { value: "false", label: t("has_password_no") }
      ]
    },
    { field: "created_at", label: t("col_created_at"), bucket: "date", operators: ["before", "after", "between"] },
    { field: "updated_at", label: t("col_updated_at"), bucket: "date", operators: ["before", "after", "between"] }
  ]
}

function connectionMatchesFilterTree(connection: MysqlConnectionRow, tree: FilterTree, t: ReturnType<typeof useT>["t"]): boolean {
  return topLevelNodes(tree).every((node) => connectionMatchesFilterNode(connection, node, t))
}

function connectionMatchesFilterNode(connection: MysqlConnectionRow, node: FilterNode, t: ReturnType<typeof useT>["t"]): boolean {
  if ("field" in node) return connectionMatchesFilter(connection, node, t)
  if ("and" in node && Array.isArray(node.and)) return node.and.every((child) => connectionMatchesFilterNode(connection, child, t))
  if ("or" in node && Array.isArray(node.or)) return node.or.some((child) => connectionMatchesFilterNode(connection, child, t))
  if ("not" in node && node.not) return !connectionMatchesFilterNode(connection, node.not, t)
  return true
}

function connectionMatchesFilter(connection: MysqlConnectionRow, chip: FilterChip, t: ReturnType<typeof useT>["t"]) {
  if (chip.field === "query") return connectionSearchText(connection, t).includes(String(chip.value || "").toLowerCase())
  if (chip.field === "label") return matchesTextFilter(connection.label, chip)
  if (chip.field === "host") return matchesTextFilter(connection.host, chip)
  if (chip.field === "port") return matchesNumberFilter(connection.port, chip)
  if (chip.field === "username") return matchesTextFilter(connection.username, chip)
  if (chip.field === "default_database") return matchesTextFilter(connection.default_database || "", chip)
  if (chip.field === "agentic_access_enabled") return matchesBooleanFilter(connection.agentic_access_enabled, chip)
  if (chip.field === "allow_writes") return matchesBooleanFilter(connection.allow_writes, chip)
  if (chip.field === "has_password") return matchesBooleanFilter(connection.has_password, chip)
  if (chip.field === "created_at") return matchesDateFilter(connection.created_at, chip)
  if (chip.field === "updated_at") return matchesDateFilter(connection.updated_at, chip)
  return true
}

function connectionSearchText(connection: MysqlConnectionRow, t: ReturnType<typeof useT>["t"]) {
  return [
    connection.label,
    engineName(connection),
    connection.default_schema,
    connection.host,
    String(connection.port),
    connection.username,
    connection.default_database,
    connection.agentic_access_enabled ? t("agentic_enabled") : t("agentic_disabled"),
    connection.allow_writes ? t("allow_writes_enabled") : t("allow_writes_disabled"),
    connection.has_password ? t("has_password_yes") : t("has_password_no"),
    connection.legacy_credentials ? t("credential_scope_legacy") : connection.credential_scope_type
  ]
    .filter(Boolean)
    .join(" ")
    .toLowerCase()
}

function ConnectionId({ id }: { id: number }) {
  const { t } = useT("mysql_db_browser")
  return (
    <div className="flex flex-wrap items-center gap-1 text-xs text-text-muted">
      {t("tool_connection_id_label")}
      <CopyableSlug slug={String(id)} />
    </div>
  )
}

function connectionColumns({
  onBrowse,
  onEdit,
  onNotice,
  t
}: {
  onBrowse: (connection: MysqlConnectionRow) => void
  onEdit: (connection: MysqlConnectionRow) => void
  onNotice: (message: string | null) => void
  t: ReturnType<typeof useT>["t"]
}): Array<AdminEventLogTableColumn<MysqlConnectionRow>> {
  return [
    {
      key: "connection",
      header: t("col_connection"),
      render: (connection) => (
        <div className="min-w-48 max-w-80">
          <p className="font-medium text-gray-900 dark:text-gray-100">
            {connection.label}
            <span className="ml-2 text-xs text-text-muted">{engineName(connection)}</span>
          </p>
          <p className="mt-1 break-all font-mono text-xs text-gray-500 dark:text-gray-400">
            {connection.host}:{connection.port}
          </p>
          <ConnectionId id={connection.id} />
        </div>
      ),
      sort: "label",
      sortValue: (connection) => connection.label
    },
    {
      key: "database",
      header: t("col_database"),
      render: (connection) => (
        <div className="min-w-36 space-y-1 text-xs text-gray-500 dark:text-gray-400">
          <p className="text-sm text-gray-900 dark:text-gray-100">{connection.default_database || "-"}</p>
          {connection.engine === "postgresql" && (
            <p>
              {t("schema")} · {schemaName(connection, t)}
            </p>
          )}
          <p>{connection.username}</p>
          <StatusBadge tone={connection.has_password ? "success" : "neutral"}>
            {connection.has_password ? t("has_password_yes") : t("has_password_no")}
          </StatusBadge>
        </div>
      ),
      sort: "default_database",
      sortValue: (connection) => connection.default_database || ""
    },
    {
      key: "access",
      header: t("col_access"),
      render: (connection) => (
        <div className="min-w-40 space-y-2 text-xs text-gray-600 dark:text-gray-300">
          <div>
            {connection.legacy_credentials ? (
              <StatusBadge tone="warning">{t("credential_scope_legacy")}</StatusBadge>
            ) : (
              t(`credential_scope_${connection.credential_scope_type || "user"}`)
            )}
          </div>
          <div className="flex flex-wrap gap-1.5">
            <StatusBadge tone={connection.agentic_access_enabled ? "success" : "neutral"}>
              {t("col_agentic_access")} · {connection.agentic_access_enabled ? t("agentic_enabled") : t("agentic_disabled")}
            </StatusBadge>
            <StatusBadge tone={connection.allow_writes ? "warning" : "neutral"}>
              {connection.allow_writes ? t("allow_writes_enabled") : t("allow_writes_disabled")}
            </StatusBadge>
          </div>
        </div>
      ),
      sort: "credential_scope",
      sortValue: (connection) => (connection.legacy_credentials ? "legacy" : connection.credential_scope_type || "")
    },
    {
      key: "created_at",
      header: t("col_created_at"),
      defaultVisible: false,
      render: (connection) => new Date(connection.created_at).toLocaleString(),
      sort: "created_at",
      sortValue: (connection) => connection.created_at
    },
    {
      key: "updated_at",
      header: t("col_updated_at"),
      defaultVisible: false,
      render: (connection) => new Date(connection.updated_at).toLocaleString(),
      sort: "updated_at",
      sortValue: (connection) => connection.updated_at
    },
    {
      key: "actions",
      header: <span className="sr-only">{t("col_actions")}</span>,
      label: t("col_actions"),
      pin: "end",
      render: (connection) => (
        <ConnectionActions align="end" connection={connection} onBrowse={() => onBrowse(connection)} onEdit={() => onEdit(connection)} onNotice={onNotice} />
      ),
      required: true
    }
  ]
}

function matchesTextFilter(value: string, chip: FilterChip) {
  const target = value.toLowerCase()
  const expected = String(chip.value || "").toLowerCase()
  if (chip.op === "is") return target === expected
  if (chip.op === "is_not") return target !== expected
  if (chip.op === "is_set") return value.trim().length > 0
  if (chip.op === "is_unset") return value.trim().length === 0
  return target.includes(expected)
}

function matchesNumberFilter(value: number, chip: FilterChip) {
  const expected = Number(chip.value)
  if (Number.isNaN(expected)) return true
  if (chip.op === "gt") return value > expected
  if (chip.op === "lt") return value < expected
  if (chip.op === "gte") return value >= expected
  if (chip.op === "lte") return value <= expected
  return value === expected
}

function matchesBooleanFilter(value: boolean, chip: FilterChip) {
  return value === (chip.value === true || chip.value === "true")
}

function matchesDateFilter(value: string, chip: FilterChip) {
  const time = Date.parse(value)
  if (Number.isNaN(time)) return false
  if (chip.op === "before") return time < Date.parse(String(chip.value || ""))
  if (chip.op === "after") return time > Date.parse(String(chip.value || ""))
  if (chip.op === "between" && Array.isArray(chip.value)) {
    const [start, end] = chip.value.map((part) => Date.parse(String(part || "")))
    return (Number.isNaN(start) || time >= start) && (Number.isNaN(end) || time <= end)
  }
  return true
}

function filterTreeFromSearch(search: string): FilterTree {
  const encoded = new URLSearchParams(search).get("q")
  if (!encoded) return { and: [] }
  try {
    const padded = `${encoded.replace(/-/g, "+").replace(/_/g, "/")}${"=".repeat((4 - (encoded.length % 4)) % 4)}`
    const bytes = Uint8Array.from(atob(padded), (character) => character.charCodeAt(0))
    const parsed = JSON.parse(new TextDecoder().decode(bytes)) as FilterTree
    return { and: topLevelNodes(parsed) }
  } catch {
    return { and: [] }
  }
}

function topLevelNodes(tree: FilterTree): FilterNode[] {
  return tree && Array.isArray(tree.and) ? tree.and : []
}

function MobileConnectionCard({
  connection,
  onBrowse,
  onEdit,
  onNotice
}: {
  connection: MysqlConnectionRow
  onBrowse: () => void
  onEdit: () => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("mysql_db_browser")

  return (
    <article className="space-y-3 px-4 py-4">
      <div>
        <p className="font-medium text-gray-900 dark:text-gray-100">
          {connection.label}
          <span className="ml-2 text-xs text-text-muted">{engineName(connection)}</span>
        </p>
        <p className="font-mono text-xs text-gray-500 dark:text-gray-400">
          {connection.host}:{connection.port}
        </p>
        <ConnectionId id={connection.id} />
      </div>
      <DescriptionList.Root className="grid-cols-2 text-xs sm:grid-cols-2" density="compact">
        <MobileField label={t("col_username")} value={connection.username} />
        <MobileField label={t("col_default_database")} value={connection.default_database || "-"} />
        {connection.engine === "postgresql" && <MobileField label={t("schema")} value={schemaName(connection, t)} />}
        <MobileField
          label={t("col_credential_scope")}
          value={connection.legacy_credentials ? t("credential_scope_legacy") : t(`credential_scope_${connection.credential_scope_type || "user"}`)}
        />
        <MobileField label={t("col_password")}>
          <StatusBadge tone={connection.has_password ? "success" : "neutral"}>
            {connection.has_password ? t("has_password_yes") : t("has_password_no")}
          </StatusBadge>
        </MobileField>
        <MobileField label={t("col_agentic_access")}>
          <StatusBadge tone={connection.agentic_access_enabled ? "success" : "neutral"}>
            {connection.agentic_access_enabled ? t("agentic_enabled") : t("agentic_disabled")}
          </StatusBadge>
        </MobileField>
        <MobileField label={t("col_allow_writes")}>
          <StatusBadge tone={connection.allow_writes ? "warning" : "neutral"}>
            {connection.allow_writes ? t("allow_writes_enabled") : t("allow_writes_disabled")}
          </StatusBadge>
        </MobileField>
      </DescriptionList.Root>
      <ConnectionActions align="start" connection={connection} onBrowse={onBrowse} onEdit={onEdit} onNotice={onNotice} />
    </article>
  )
}

function MobileField({ children, label, value }: { children?: ReactNode; label: string; value?: string }) {
  return (
    <DescriptionList.Item descriptionClassName="truncate text-xs text-gray-700 dark:text-gray-300" label={label} termClassName="text-[10px]">
      {children ?? value}
    </DescriptionList.Item>
  )
}

function ConnectionActions({
  align,
  connection,
  onBrowse,
  onEdit,
  onNotice
}: {
  align: "start" | "end"
  connection: MysqlConnectionRow
  onBrowse: () => void
  onEdit: () => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("mysql_db_browser")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const destroy = useMutation({
    mutationFn: () => deleteMysqlConnection(connection),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey })
      onNotice(t("deleted_notice", { label: connection.label }))
    }
  })

  const test = useMutation({ mutationFn: () => testMysqlConnection(connection) })
  const deleteLabel = destroy.isPending ? t("deleting") : t("delete_button")
  const testLabel = test.isPending ? t("testing") : t("test_button")

  return (
    <div>
      <div className={`flex items-center gap-1.5 ${align === "end" ? "justify-end" : ""}`}>
        <Button aria-label={t("browse_button")} onClick={onBrowse} size="icon" title={t("browse_button")} type="button" variant="primary">
          <ActionIcon>
            <path d="M5 12h14" />
            <path d="m13 6 6 6-6 6" />
          </ActionIcon>
        </Button>

        <Button aria-label={testLabel} disabled={test.isPending} onClick={() => test.mutate()} size="icon" title={testLabel} type="button" variant="secondary">
          <ActionIcon>
            <path d="M9 3h6" />
            <path d="M10 3v6.5L5 19a1.5 1.5 0 0 0 1.3 2h11.4a1.5 1.5 0 0 0 1.3-2l-5-9.5V3" />
          </ActionIcon>
        </Button>
        <Button aria-label={t("edit_button")} onClick={onEdit} size="icon" title={t("edit_button")} type="button" variant="secondary">
          <ActionIcon>
            <path d="M12 20h9" />
            <path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z" />
          </ActionIcon>
        </Button>
        <Button
          aria-label={deleteLabel}
          disabled={destroy.isPending}
          onClick={async () => {
            if (await confirm({ message: t("confirm_delete", { label: connection.label }), destructive: true })) {
              onNotice(null)
              destroy.mutate()
            }
          }}
          size="icon"
          title={deleteLabel}
          type="button"
          variant="danger"
        >
          <ActionIcon>
            <path d="M3 6h18" />
            <path d="M8 6V4h8v2" />
            <path d="M19 6l-1 14H6L5 6" />
            <path d="M10 11v5M14 11v5" />
          </ActionIcon>
        </Button>
      </div>
      <TestResult align={align} test={test} />
      {destroy.isError ? (
        <p className={`mt-2 text-xs text-danger-text ${align === "end" ? "text-right" : ""}`} role="alert">
          {errorMessage(destroy.error, t("delete_error_fallback"))}
        </p>
      ) : null}
      {dialog}
    </div>
  )
}

function ConnectionFieldsGrid({
  idPrefix,
  onChange,
  passwordHint,
  engineLocked,
  passwordRequired,
  values,
  scopeOptions
}: {
  idPrefix: string
  onChange: (values: MysqlConnectionInput) => void
  engineLocked: boolean
  passwordHint?: string
  passwordRequired?: boolean
  values: MysqlConnectionInput
  scopeOptions?: CredentialScopeOptions
}) {
  const { t } = useT("mysql_db_browser")
  const engine = values.engine ?? "mysql"
  const postgresql = engine === "postgresql"
  const [invalidUrl, setInvalidUrl] = useState(false)

  function set<K extends keyof MysqlConnectionInput>(key: K, value: MysqlConnectionInput[K]) {
    onChange({ ...values, [key]: value })
  }

  function fillFromConnectionUrl(value: string) {
    const parsed = parseConnectionUrl(value, engine)
    setInvalidUrl(!parsed)
    if (!parsed) return

    onChange({ ...values, ...parsed })
  }

  return (
    <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
      <Form.Field controlId={`${idPrefix}-engine`}>
        <Form.Label>{t("engine")}</Form.Label>
        <Form.Select
          value={engine}
          disabled={engineLocked}
          onChange={(event) => {
            const next = event.target.value as keyof typeof engines
            setInvalidUrl(false)
            onChange({ ...EMPTY_FORM, engine: next, port: engines[next].port, tls_mode: next === "postgresql" ? "verify_full" : undefined })
          }}
        >
          {Object.entries(engines).map(([value, config]) => (
            <option key={value} value={value}>
              {config.label}
            </option>
          ))}
        </Form.Select>
      </Form.Field>
      <Form.Field className="lg:col-span-2" controlId={`${idPrefix}-connection-url`}>
        <Form.Label>{t("field_connection_url")}</Form.Label>
        <Form.Input autoComplete="new-password" onChange={(event) => fillFromConnectionUrl(event.target.value)} type="password" value="" />
        <Form.HelpText>{invalidUrl ? t("invalid_url") : postgresql ? t("postgres_url") : t("field_connection_url_hint")}</Form.HelpText>
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-label`}>
        <Form.Label>{t("field_label")}</Form.Label>
        <Form.Input onChange={(event) => set("label", event.target.value)} required type="text" value={values.label} />
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-host`}>
        <Form.Label>{t("field_host")}</Form.Label>
        <Form.Input onChange={(event) => set("host", event.target.value)} required type="text" value={values.host} />
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-port`}>
        <Form.Label>{t("field_port")}</Form.Label>
        <Form.Input max={65535} min={1} onChange={(event) => set("port", Number(event.target.value))} required type="number" value={values.port} />
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-username`}>
        <Form.Label>{t("field_username")}</Form.Label>
        <Form.Input onChange={(event) => set("username", event.target.value)} required type="text" value={values.username} />
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-password`}>
        <Form.Label>{t("field_password")}</Form.Label>
        <Form.Input
          autoComplete="new-password"
          onChange={(event) => set("password", event.target.value)}
          required={passwordRequired}
          type="password"
          value={values.password ?? ""}
        />
        {passwordHint ? <Form.HelpText>{passwordHint}</Form.HelpText> : null}
      </Form.Field>
      <Form.Field controlId={`${idPrefix}-default-database`}>
        <Form.Label>
          {t("field_default_database")} {!postgresql && <span className="font-normal text-text-muted">{t("field_default_database_optional")}</span>}
        </Form.Label>
        <Form.Input required={postgresql} onChange={(event) => set("default_database", event.target.value)} type="text" value={values.default_database} />
      </Form.Field>
      {postgresql && (
        <>
          <Form.Field controlId={`${idPrefix}-schema`}>
            <Form.Label>{t("schema")}</Form.Label>
            <Form.Input value={values.default_schema ?? ""} onChange={(event) => set("default_schema", event.target.value)} />
          </Form.Field>
          <Form.Field controlId={`${idPrefix}-path`}>
            <Form.Label>{t("search_path")}</Form.Label>
            <Form.Input
              value={values.search_path?.join(",") ?? ""}
              onChange={(event) => set("search_path", event.target.value ? event.target.value.split(",") : [])}
            />
            <Form.HelpText>{t("path_hint")}</Form.HelpText>
          </Form.Field>
          <p className="text-sm text-text-muted">{t("tls_hint")}</p>
        </>
      )}
      <Form.Field controlId={`${idPrefix}-credential-scope`}>
        <Form.Label>{t("field_credential_scope")}</Form.Label>
        <Form.Select
          onChange={(event) =>
            onChange({ ...values, credential_scope_type: event.target.value as MysqlConnectionInput["credential_scope_type"], credential_scope_id: undefined })
          }
          value={values.credential_scope_type}
        >
          {scopeOptions?.scopes.map((scope) => (
            <option key={scope.value} value={scope.value}>
              {t(`credential_scope_${scope.value}`)}
            </option>
          ))}
        </Form.Select>
        <Form.HelpText>{t("field_credential_scope_hint")}</Form.HelpText>
      </Form.Field>
      {values.credential_scope_type !== "instance" ? (
        <Form.Field controlId={`${idPrefix}-credential-scope-target`}>
          <Form.Label>{t("field_credential_scope_target")}</Form.Label>
          <Form.Select
            onChange={(event) => set("credential_scope_id", Number(event.target.value))}
            required={values.credential_scope_type !== "user"}
            value={values.credential_scope_id || ""}
          >
            <option value="">{t("field_credential_scope_target_default")}</option>
            {(values.credential_scope_type === "user"
              ? scopeOptions?.users
              : values.credential_scope_type === "repository"
                ? scopeOptions?.repositories
                : scopeOptions?.teams
            )?.map((target) => (
              <option key={target.id} value={target.id}>
                {target.label}
              </option>
            ))}
          </Form.Select>
        </Form.Field>
      ) : null}
      <Form.Field className="sm:col-span-2 lg:col-span-3" controlId={`${idPrefix}-agentic-access`}>
        <Form.Checkbox
          checked={values.agentic_access_enabled}
          className="mt-0.5 rounded border-gray-300 dark:border-gray-600"
          label={t("field_agentic_access")}
          onChange={(event) => set("agentic_access_enabled", event.target.checked)}
        />
        <Form.HelpText>{postgresql ? t("postgresql_hint") : t("field_agentic_access_hint")}</Form.HelpText>
      </Form.Field>
      {!postgresql && (
        <Form.Field className="sm:col-span-2 lg:col-span-3" controlId={`${idPrefix}-allow-writes`}>
          <Form.Checkbox
            checked={values.allow_writes}
            className="mt-0.5 rounded border-gray-300 dark:border-gray-600"
            label={t("field_allow_writes")}
            onChange={(event) => set("allow_writes", event.target.checked)}
          />
          <Form.HelpText>{t("field_allow_writes_hint")}</Form.HelpText>
        </Form.Field>
      )}
    </div>
  )
}

function ActionIcon({ children }: { children: ReactNode }) {
  return (
    <svg
      aria-hidden="true"
      className="h-4 w-4"
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="2"
      viewBox="0 0 24 24"
    >
      {children}
    </svg>
  )
}

function TestResult({
  align,
  test
}: {
  align: "start" | "end"
  test: { isSuccess: boolean; isError: boolean; data?: MysqlConnectionTestResult; error: unknown }
}) {
  const { t } = useT("mysql_db_browser")
  const alignment = align === "end" ? "text-right" : ""
  return (
    <>
      {test.isSuccess && test.data ? (
        test.data.success ? (
          <p className={`mt-2 text-xs text-emerald-700 dark:text-emerald-300 ${alignment}`}>{t("test_success")}</p>
        ) : (
          <p className={`mt-2 text-xs text-danger-text ${alignment}`}>{t("test_failure", { error: test.data.error || "" })}</p>
        )
      ) : null}
      {test.isError ? <p className={`mt-2 text-xs text-danger-text ${alignment}`}>{errorMessage(test.error, t("test_error_fallback"))}</p> : null}
    </>
  )
}

function TestButton({ onTest }: { onTest: () => Promise<MysqlConnectionTestResult> }) {
  const { t } = useT("mysql_db_browser")
  const test = useMutation({ gcTime: 0, mutationFn: onTest })

  return (
    <div className="flex flex-col items-start gap-1">
      <Button disabled={test.isPending} onClick={() => test.mutate()} type="button" variant="secondary">
        {test.isPending ? t("testing") : t("test_button")}
      </Button>
      {test.isSuccess ? (
        test.data.success ? (
          <p className="text-xs text-emerald-700 dark:text-emerald-300">{t("test_success")}</p>
        ) : (
          <p className="text-xs text-danger-text">{t("test_failure", { error: test.data.error || "" })}</p>
        )
      ) : null}
      {test.isError ? <p className="text-xs text-danger-text">{errorMessage(test.error, t("test_error_fallback"))}</p> : null}
    </div>
  )
}

function schemaName(connection: MysqlConnectionRow, t: ReturnType<typeof useT>["t"]) {
  return connection.default_schema || connection.search_path?.[0] || t("server_default")
}

function SchemaBrowser({
  review,
  action,
  onActionHandled,
  connection,
  initialSelection,
  onBack
}: {
  connection: MysqlConnectionRow
  review: ReviewedProfile | null
  action: string | null
  onActionHandled: (value: null) => void
  initialSelection: BrowseSelection | null
  onBack: () => void
}) {
  const { t } = useT("mysql_db_browser")
  const { label } = connection
  const connectionId = review ?? connection.id
  const postgresql = connection.engine === "postgresql"
  const context = [
    engineName(connection),
    `${t("col_database")} · ${connection.default_database || t("server_default")}`,
    postgresql && `${t("schema")} · ${schemaName(connection, t)}`,
    t(connection.allow_writes ? "allow_writes_enabled" : "allow_writes_disabled")
  ]
    .filter(Boolean)
    .join(" · ")
  const [browserTab, setBrowserTab] = useState<"browse" | "query" | "live">("browse")
  const [expandedDatabases, setExpandedDatabases] = useState<Set<string>>(() => new Set(initialSelection ? [initialSelection.database] : []))
  const [selected, setSelected] = useState<{ database: string; table: string } | null>(initialSelection)
  const [tableTab, setTableTab] = useState<"content" | "structure" | "builder">(initialSelection?.tab ?? "content")
  const databases = useQuery({
    queryKey: ["mysql_db_browser", "schema", connectionId, "databases"],
    queryFn: () => fetchMysqlDatabases(connectionId)
  })

  const [picker, setPicker] = useState<string | null>(null)
  const [pickerDatabase, setPickerDatabase] = useState<string | null>(null)
  useActionPublisher({ focus: picker ? { type: "connection_form", id: picker, revision: connection.updated_at } : undefined })
  useEffect(() => {
    if (!action) return
    if (action === "execute") setBrowserTab("query")
    else if (action === "build" && selected) {
      setBrowserTab("browse")
      setTableTab("builder")
    } else {
      setPickerDatabase(selected?.database ?? null)
      setPicker(action)
    }
    onActionHandled(null)
  }, [action, selected, onActionHandled])

  function toggleDatabase(name: string) {
    setExpandedDatabases((previous) => {
      const next = new Set(previous)
      if (next.has(name)) {
        next.delete(name)
      } else {
        next.add(name)
      }
      return next
    })
  }

  function selectTable(database: string, table: string) {
    setSelected({ database, table })
    setTableTab("content")
  }

  return (
    <section className="flex h-full min-h-0 flex-col gap-4">
      {picker && (
        <Modal open labelledBy="schema-picker" onClose={() => setPicker(null)} className="w-full max-w-lg space-y-3 rounded-lg bg-surface p-5 shadow-xl">
          <h2 id="schema-picker" className="font-semibold">
            {t("actions." + picker)} · {label}
          </h2>
          {databases.isPending && <Panel>{t("loading_databases")}</Panel>}
          {databases.isError && <Panel tone="error">{t("error_loading_databases")}</Panel>}
          {databases.data?.databases.length === 0 && <Panel>{t("tool_no_databases")}</Panel>}
          <ul className="max-h-[55dvh] divide-y divide-border overflow-y-auto">
            {databases.data?.databases.map((database) =>
              picker === "choose_database" ? (
                <li key={database.name}>
                  <Button
                    variant="secondary"
                    onClick={() => {
                      setExpandedDatabases(new Set([database.name]))
                      setSelected(null)
                      setBrowserTab("browse")
                      setPicker(null)
                    }}
                  >
                    {database.name}
                  </Button>
                </li>
              ) : (
                <DatabaseNode
                  key={database.name}
                  database={database}
                  connectionId={connectionId}
                  expanded={pickerDatabase === database.name}
                  onToggle={() => setPickerDatabase(pickerDatabase === database.name ? null : database.name)}
                  selectedTable={selected?.database === database.name ? selected.table : null}
                  onSelectTable={(table) => {
                    setExpandedDatabases(new Set([database.name]))
                    selectTable(database.name, table)
                    if (picker === "build") setTableTab("builder")
                    setBrowserTab("browse")
                    setPicker(null)
                  }}
                />
              )
            )}
          </ul>
          <Button variant="secondary" onClick={() => setPicker(null)}>
            {t("cancel_button")}
          </Button>
        </Modal>
      )}
      <Page.Header className="shrink-0 items-center">
        <Page.HeadingGroup>
          <Page.Title>{t("browse_heading", { label })}</Page.Title>
          <Page.Description>{context}</Page.Description>
          {browserTab === "browse" && <p className="text-xs text-text-muted">{postgresql ? t("postgresql_browse") : t("browse_description")}</p>}
        </Page.HeadingGroup>
        <Page.Actions>
          <button
            className="rounded border border-gray-300 dark:border-gray-600 px-3 py-1.5 text-sm font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-800"
            onClick={onBack}
            type="button"
          >
            {t("back_to_connections")}
          </button>
        </Page.Actions>
      </Page.Header>

      <Page.Nav className="flex shrink-0 gap-1 border-b border-gray-200 dark:border-gray-800" role="tablist">
        <TabButton active={browserTab === "browse"} onClick={() => setBrowserTab("browse")}>
          {t("tab_browse")}
        </TabButton>
        <TabButton active={browserTab === "query"} onClick={() => setBrowserTab("query")}>
          {t("tab_query")}
        </TabButton>
        {!postgresql && (
          <TabButton active={browserTab === "live"} onClick={() => setBrowserTab("live")}>
            {t("tab_live")}
          </TabButton>
        )}
      </Page.Nav>

      {browserTab === "browse" ? (
        <>
          {databases.isPending ? <Panel>{t(postgresql ? "loading_schemas" : "loading_databases")}</Panel> : null}
          {databases.isError ? <Panel tone="error">{errorMessage(databases.error, t(postgresql ? "error_schemas" : "error_loading_databases"))}</Panel> : null}

          {databases.isSuccess ? (
            <div className="grid min-h-0 flex-1 gap-4 lg:grid-cols-[280px_1fr]">
              <nav
                aria-label={t(postgresql ? "schema_tree" : "aria_schema_tree")}
                className="h-full min-h-0 overflow-y-auto rounded border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-950"
              >
                <ul className="divide-y divide-gray-100 dark:divide-gray-900 text-sm">
                  {postgresql && <li className="p-2 text-xs text-text-muted">{databases.data.databases.length ? t("schema_tree") : t("no_schemas")}</li>}
                  {databases.data.databases.map((database) => (
                    <DatabaseNode
                      connectionId={connectionId}
                      database={database}
                      expanded={expandedDatabases.has(database.name)}
                      key={database.name}
                      onSelectTable={(table) => selectTable(database.name, table)}
                      onToggle={() => toggleDatabase(database.name)}
                      selectedTable={selected?.database === database.name ? selected.table : null}
                    />
                  ))}
                </ul>
              </nav>

              <div className="flex h-full min-h-0 min-w-0 flex-col overflow-hidden rounded border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-950">
                {selected ? (
                  <div className="flex h-full min-h-0 flex-col">
                    {tableTab !== "structure" && (
                      <p className="truncate px-3 pt-2 font-mono text-xs">
                        {selected.database}.{selected.table}
                      </p>
                    )}
                    <div className="flex shrink-0 gap-1 border-b border-gray-200 dark:border-gray-800 px-2" role="tablist">
                      <TabButton active={tableTab === "content"} onClick={() => setTableTab("content")}>
                        {t("tab_content")}
                      </TabButton>
                      <TabButton active={tableTab === "structure"} onClick={() => setTableTab("structure")}>
                        {t("tab_structure")}
                      </TabButton>
                      <TabButton active={tableTab === "builder"} onClick={() => setTableTab("builder")}>
                        {t("tab_builder")}
                      </TabButton>
                    </div>
                    <div className="min-h-0 flex-1 overflow-y-auto">
                      {tableTab === "content" ? (
                        <MysqlContentTab key={JSON.stringify(selected)} connectionId={connectionId} database={selected.database} table={selected.table} />
                      ) : tableTab === "structure" ? (
                        <TableDetail connectionId={connectionId} database={selected.database} table={selected.table} />
                      ) : (
                        <MysqlQueryBuilderTab key={JSON.stringify(selected)} connectionId={connectionId} database={selected.database} table={selected.table} />
                      )}
                    </div>
                  </div>
                ) : (
                  <p className="p-4 text-sm text-gray-500 dark:text-gray-400">{t("select_table_hint")}</p>
                )}
              </div>
            </div>
          ) : null}
        </>
      ) : null}

      {browserTab === "query" ? (
        <div className="flex h-full min-h-0 flex-col overflow-y-auto rounded border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-950 p-4">
          <MysqlQueryTab context={context} writable={connection.allow_writes} postgresql={postgresql} connectionId={connectionId} />
        </div>
      ) : null}

      {browserTab === "live" ? (
        <div className="flex h-full min-h-0 flex-col overflow-y-auto rounded border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-950 p-4">
          <MysqlLiveTab connectionId={connectionId} />
        </div>
      ) : null}
    </section>
  )
}

function TabButton({ active, children, onClick }: { active: boolean; children: ReactNode; onClick: () => void }) {
  return (
    <button
      aria-selected={active}
      className={`border-b-2 px-3 py-2 text-sm font-medium ${
        active
          ? "border-brand text-brand dark:text-brand-emphasis"
          : "border-transparent text-gray-500 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100"
      }`}
      onClick={onClick}
      role="tab"
      type="button"
    >
      {children}
    </button>
  )
}

function DatabaseNode({
  connectionId,
  database,
  expanded,
  onSelectTable,
  onToggle,
  selectedTable
}: {
  connectionId: BrowserTarget
  database: { name: string; system_schema: boolean }
  expanded: boolean
  onSelectTable: (table: string) => void
  onToggle: () => void
  selectedTable: string | null
}) {
  const { t } = useT("mysql_db_browser")
  const tables = useQuery({
    queryKey: ["mysql_db_browser", "schema", connectionId, "tables", database.name],
    queryFn: () => fetchMysqlTables(connectionId, database.name),
    enabled: expanded
  })

  return (
    <li>
      <button
        aria-expanded={expanded}
        className="flex w-full items-center justify-between gap-2 px-3 py-2 text-left hover:bg-gray-50 dark:hover:bg-gray-900"
        onClick={onToggle}
        type="button"
      >
        <span className="flex min-w-0 items-center gap-2">
          <span aria-hidden className="text-gray-400 dark:text-gray-600">
            {expanded ? "▾" : "▸"}
          </span>
          <span className="truncate font-medium text-gray-900 dark:text-gray-100">{database.name}</span>
        </span>
        {database.system_schema ? (
          <span className="shrink-0 rounded bg-gray-100 dark:bg-gray-800 px-1.5 py-0.5 text-[10px] font-semibold uppercase text-text-muted">
            {t("system_schema_badge")}
          </span>
        ) : null}
      </button>

      {expanded ? (
        <div className="pb-1 pl-5 pr-2">
          {tables.isPending ? <p className="py-1 text-xs text-gray-500 dark:text-gray-400">{t("loading_tables")}</p> : null}
          {tables.isError ? <p className="py-1 text-xs text-red-700 dark:text-red-300">{errorMessage(tables.error, t("error_loading_tables"))}</p> : null}
          {tables.isSuccess && !tables.data.available ? (
            <p className="py-1 text-xs text-red-700 dark:text-red-300">{tables.data.error.hint || tables.data.error.message}</p>
          ) : null}
          {tables.isSuccess && tables.data.available ? (
            tables.data.tables.length === 0 ? (
              <p className="py-1 text-xs text-gray-500 dark:text-gray-400">{t("no_tables")}</p>
            ) : (
              <>
                <ul className="space-y-0.5">
                  {tables.data.tables.map((table) => (
                    <li key={table.name}>
                      <button
                        className={`block w-full truncate rounded px-2 py-1 text-left text-xs ${
                          selectedTable === table.name
                            ? "bg-brand/10 font-medium text-brand dark:text-brand-emphasis"
                            : "text-gray-600 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-900"
                        }`}
                        onClick={() => onSelectTable(table.name)}
                        type="button"
                      >
                        {table.name}
                      </button>
                    </li>
                  ))}
                </ul>
                {tables.data.truncated ? <p className="py-1 text-xs text-amber-700 dark:text-amber-400">{t("tables_truncated")}</p> : null}
              </>
            )
          ) : null}
        </div>
      ) : null}
    </li>
  )
}

function TableDetail({ connectionId, database, table }: { connectionId: BrowserTarget; database: string; table: string }) {
  const { t } = useT("mysql_db_browser")
  const detail = useQuery({
    queryKey: ["mysql_db_browser", "schema", connectionId, "table", database, table],
    queryFn: () => fetchMysqlTableDetail(connectionId, database, table)
  })

  if (detail.isPending) {
    return <p className="p-4 text-sm text-gray-500 dark:text-gray-400">{t("loading_table")}</p>
  }

  if (detail.isError) {
    return <p className="p-4 text-sm text-red-700 dark:text-red-300">{errorMessage(detail.error, t("error_loading_table"))}</p>
  }

  const data: MysqlTableDetailResponse = detail.data

  return (
    <div className="space-y-4 p-4">
      <header>
        <h3 className="font-mono text-sm font-semibold text-gray-900 dark:text-gray-100">
          {data.database}.{data.table}
        </h3>
        {data.info.available ? (
          <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">
            {t("table_meta", {
              engine: data.info.engine || "-",
              rows: formatApproxCount(data.info.approximate_row_count),
              size: formatBytes((data.info.data_length_bytes || 0) + (data.info.index_length_bytes || 0))
            })}
          </p>
        ) : (
          <p className="mt-1 text-xs text-red-700 dark:text-red-300">{data.info.error.hint || data.info.error.message}</p>
        )}
      </header>

      <SchemaSection heading={t("columns_heading")} section={data.columns}>
        {(columns: MysqlColumn[]) => (
          <DataTable.Root className="text-xs" density="compact">
            <DataTable.Header>
              <DataTable.Row>
                <DataTable.HeadCell>{t("col_column_name")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_column_type")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_column_nullable")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_column_key")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_column_default")}</DataTable.HeadCell>
                <DataTable.HeadCell>{t("col_column_extra")}</DataTable.HeadCell>
              </DataTable.Row>
            </DataTable.Header>
            <DataTable.Body>
              {columns.map((column) => (
                <DataTable.Row key={column.name}>
                  <DataTable.Cell className="font-mono text-gray-900 dark:text-gray-100">{column.name}</DataTable.Cell>
                  <DataTable.Cell className="text-gray-600 dark:text-gray-400">{column.column_type}</DataTable.Cell>
                  <DataTable.Cell className="text-gray-600 dark:text-gray-400">{column.nullable ? t("yes") : t("no")}</DataTable.Cell>
                  <DataTable.Cell className="text-gray-600 dark:text-gray-400">{column.key || "-"}</DataTable.Cell>
                  <DataTable.Cell className="max-w-[160px] truncate text-gray-600 dark:text-gray-400">{column.default ?? "-"}</DataTable.Cell>
                  <DataTable.Cell className="text-gray-600 dark:text-gray-400">{column.extra || "-"}</DataTable.Cell>
                </DataTable.Row>
              ))}
            </DataTable.Body>
          </DataTable.Root>
        )}
      </SchemaSection>

      <SchemaSection heading={t("indexes_heading")} section={data.indexes}>
        {(indexes: MysqlIndex[]) =>
          indexes.length === 0 ? (
            <p className="text-xs text-gray-500 dark:text-gray-400">{t("no_indexes")}</p>
          ) : (
            <ul className="space-y-1 text-xs">
              {indexes.map((index) => (
                <li className="text-gray-700 dark:text-gray-300" key={index.name}>
                  <span className="font-mono font-medium">{index.name}</span>{" "}
                  <span className="text-gray-500 dark:text-gray-400">
                    ({index.columns.join(", ")}){index.unique ? ` · ${t("unique_badge")}` : ""}
                  </span>
                </li>
              ))}
            </ul>
          )
        }
      </SchemaSection>

      <SchemaSection heading={t("foreign_keys_heading")} section={data.foreign_keys}>
        {(foreignKeys: MysqlForeignKey[]) =>
          foreignKeys.length === 0 ? (
            <p className="text-xs text-gray-500 dark:text-gray-400">{t("no_foreign_keys")}</p>
          ) : (
            <ul className="space-y-1 text-xs">
              {foreignKeys.map((fk) => (
                <li className="font-mono text-gray-700 dark:text-gray-300" key={fk.constraint_name}>
                  {fk.from_table}.{fk.from_column} <span aria-hidden="true">→</span> {fk.to_table}.{fk.to_column}
                </li>
              ))}
            </ul>
          )
        }
      </SchemaSection>
    </div>
  )
}

function SchemaSection<TRow>({ children, heading, section }: { children: (rows: TRow[]) => ReactNode; heading: string; section: MysqlSection<TRow> }) {
  const { t } = useT("mysql_db_browser")

  return (
    <div>
      <h4 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{heading}</h4>
      <div className="mt-2">
        {section.available ? (
          <>
            {children(section.rows)}
            {section.truncated ? <p className="mt-1 text-xs text-amber-700 dark:text-amber-400">{t("rows_truncated")}</p> : null}
          </>
        ) : (
          <p className="text-xs text-red-700 dark:text-red-300">{section.error.hint || section.error.message}</p>
        )}
      </div>
    </div>
  )
}

function formatApproxCount(value: number | null) {
  return value === null ? "-" : value.toLocaleString()
}

function formatBytes(bytes: number) {
  if (!bytes) return "0 B"
  const units = ["B", "KB", "MB", "GB", "TB"]
  const exponent = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1)
  const value = bytes / 1024 ** exponent
  return `${value.toFixed(exponent === 0 ? 0 : 1)} ${units[exponent]}`
}

function StatusBadge({ children, tone }: { children: ReactNode; tone: "success" | "neutral" | "warning" }) {
  const classes =
    tone === "success"
      ? "bg-emerald-50 text-emerald-700 dark:bg-emerald-950 dark:text-emerald-300"
      : tone === "warning"
        ? "bg-amber-50 text-amber-700 dark:bg-amber-950 dark:text-amber-300"
        : "bg-gray-100 text-gray-600 dark:bg-gray-800 dark:text-gray-400"
  return <span className={`inline-flex items-center rounded px-2 py-0.5 text-xs font-medium ${classes}`}>{children}</span>
}

function useMediaQuery(query: string, defaultMatches: boolean) {
  const [matches, setMatches] = useState(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return defaultMatches

    return window.matchMedia(query).matches
  })

  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return

    const media = window.matchMedia(query)
    const updateMatches = () => setMatches(media.matches)
    updateMatches()

    if (typeof media.addEventListener === "function") {
      media.addEventListener("change", updateMatches)
      return () => media.removeEventListener("change", updateMatches)
    }

    media.addListener(updateMatches)
    return () => media.removeListener(updateMatches)
  }, [query])

  return matches
}

function Panel({ children, tone = "neutral" }: { children: ReactNode; tone?: "neutral" | "error" | "success" }) {
  const classes =
    tone === "error"
      ? "border-red-200 bg-red-50 text-red-800 dark:border-red-900 dark:bg-red-950 dark:text-red-200"
      : tone === "success"
        ? "border-emerald-200 bg-emerald-50 text-emerald-800 dark:border-emerald-900 dark:bg-emerald-950 dark:text-emerald-200"
        : "border-gray-200 bg-white text-gray-700 dark:border-gray-800 dark:bg-gray-950 dark:text-gray-200"
  return <div className={`rounded border px-4 py-3 text-sm ${classes}`}>{children}</div>
}

export default MysqlConnections
