import { stubClipboardWriteText } from "@app/test/app/domGlobals"
import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { I18nextProvider } from "react-i18next"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import i18n from "@app/i18n"
import { MysqlConnections } from "./MysqlConnections"

function dataTransfer() {
  return { dropEffect: "", effectAllowed: "", getData: vi.fn(), setData: vi.fn() }
}

function encodeFilterTree(tree: Record<string, unknown>) {
  return btoa(unescape(encodeURIComponent(JSON.stringify(tree))))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "")
}

function querySql(body: Record<string, unknown> | undefined): string | undefined {
  const mysqlQuery = body?.mysql_query as { sql?: string } | undefined
  return mysqlQuery?.sql
}

function stagingConnection(overrides: Record<string, unknown> = {}) {
  return {
    id: 1,
    label: "Staging",
    host: "db.staging.internal",
    port: 3306,
    username: "app",
    default_database: "staging",
    agentic_access_enabled: false,
    allow_writes: false,
    has_password: true,
    credential_scope_type: "instance",
    credential_scope_id: null,
    legacy_credentials: false,
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
    ...overrides
  }
}

function setupFetchMock(
  initial = [stagingConnection()],
  options: { widePreview?: boolean; createDelay?: Promise<void>; createError?: boolean; statementSummariesUnavailable?: boolean } = {}
) {
  let connections = initial
  let nextId = Math.max(0, ...initial.map((connection) => connection.id)) + 1
  const calls: { body?: Record<string, unknown>; method: string; url: string }[] = []

  const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input)
    const method = (init?.method || "GET").toUpperCase()
    const body = init?.body ? JSON.parse(String(init.body)) : undefined
    calls.push({ body, method, url })

    if (url === "/api/v1/app/admin/mysql_connections" && method === "GET") {
      return Promise.resolve(
        jsonResponse({
          mysql_connections: connections.filter((row) => !("engine" in row)),
          postgresql_connections: connections.filter((row) => "engine" in row),
          credential_scope_options: {
            scopes: [
              { value: "user", label: "User" },
              { value: "repository", label: "Repository" },
              { value: "team", label: "Team" },
              { value: "instance", label: "Instance" }
            ],
            users: [{ id: 7, label: "Admin" }],
            repositories: [{ id: 9, label: "acme/widgets" }],
            teams: [{ id: 11, label: "Platform" }]
          }
        })
      )
    }
    if (url === "/api/v1/app/admin/mysql_connections/credential_scope_options" && method === "GET") {
      return Promise.resolve(
        jsonResponse({
          credential_scope_options: {
            scopes: [
              { value: "user", label: "User" },
              { value: "repository", label: "Repository" },
              { value: "team", label: "Team" },
              { value: "instance", label: "Instance" }
            ],
            users: [{ id: 7, label: "Admin" }],
            repositories: [{ id: 9, label: "acme/widgets" }],
            teams: [{ id: 11, label: "Platform" }]
          }
        })
      )
    }
    if (url === "/api/v1/app/admin/mysql_connections" && method === "POST") {
      await options.createDelay
      if (options.createError) {
        return jsonResponse({ error: { code: "validation_failed", message: "Host can't be blank" } }, 422)
      }
      const created = { ...stagingConnection(), has_password: Boolean(body?.mysql_connection?.password), ...body?.mysql_connection, id: nextId }
      nextId += 1
      connections = [...connections, created]
      return Promise.resolve(jsonResponse({ mysql_connection: created }, 201))
    }
    if (url === "/api/v1/app/admin/mysql_connections/test" && method === "POST") {
      return Promise.resolve(jsonResponse({ success: false, error: "Access denied" }))
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/test$/.test(url) && method === "POST") {
      return Promise.resolve(jsonResponse({ success: true }))
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+$/.test(url) && method === "PATCH") {
      const id = Number(url.split("/").pop())
      connections = connections.map((connection) => (connection.id === id ? { ...connection, ...body?.mysql_connection } : connection))
      return Promise.resolve(jsonResponse({ mysql_connection: connections.find((connection) => connection.id === id) }))
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+$/.test(url) && method === "DELETE") {
      const id = Number(url.split("/").pop())
      connections = connections.filter((connection) => connection.id !== id)
      return Promise.resolve(new Response(null, { status: 204 }))
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema(?:\?.*)?$/.test(url) && method === "GET") {
      return Promise.resolve(
        jsonResponse({
          available: true,
          generated_at: "2026-01-01T00:00:00Z",
          databases: [
            { name: "app_staging", system_schema: false, default_character_set: "utf8mb4", default_collation: "utf8mb4_0900_ai_ci" },
            { name: "information_schema", system_schema: true, default_character_set: "utf8", default_collation: "utf8_general_ci" }
          ]
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema\/app_staging\/tables(?:\?.*)?$/.test(url) && method === "GET") {
      return Promise.resolve(
        jsonResponse({
          available: true,
          generated_at: "2026-01-01T00:00:00Z",
          database: "app_staging",
          system_schema: false,
          truncated: false,
          tables: [
            {
              name: "users",
              type: "BASE TABLE",
              engine: "InnoDB",
              approximate_row_count: 12,
              data_length_bytes: 1024,
              index_length_bytes: 512,
              created_at: null,
              updated_at: null,
              comment: null
            },
            {
              name: "accounts",
              type: "BASE TABLE",
              engine: "InnoDB",
              approximate_row_count: 3,
              data_length_bytes: 100,
              index_length_bytes: 50,
              created_at: null,
              updated_at: null,
              comment: null
            }
          ]
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema\/app_staging\/tables\/users(?:\?.*)?$/.test(url) && method === "GET") {
      return Promise.resolve(
        jsonResponse({
          database: "app_staging",
          table: "users",
          system_schema: false,
          generated_at: "2026-01-01T00:00:00Z",
          info: {
            available: true,
            type: "BASE TABLE",
            engine: "InnoDB",
            approximate_row_count: 12,
            data_length_bytes: 1024,
            index_length_bytes: 512,
            auto_increment: 13,
            created_at: null,
            updated_at: null,
            collation: "utf8mb4_0900_ai_ci",
            comment: null
          },
          columns: {
            available: true,
            truncated: false,
            rows: [
              {
                name: "id",
                column_type: "bigint",
                data_type: "bigint",
                nullable: false,
                key: "PRI",
                default: null,
                extra: "auto_increment",
                character_max_length: null,
                numeric_precision: 20,
                numeric_scale: 0,
                comment: null
              },
              {
                name: "email",
                column_type: "varchar(255)",
                data_type: "varchar",
                nullable: true,
                key: null,
                default: null,
                extra: null,
                character_max_length: 255,
                numeric_precision: null,
                numeric_scale: null,
                comment: null
              }
            ]
          },
          indexes: {
            available: true,
            truncated: false,
            rows: [{ name: "PRIMARY", unique: true, type: "BTREE", columns: ["id"] }]
          },
          foreign_keys: {
            available: true,
            truncated: false,
            rows: [
              {
                constraint_name: "fk_users_account",
                direction: "outgoing",
                from_table: "users",
                from_column: "account_id",
                to_table: "accounts",
                to_column: "id"
              }
            ]
          }
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema\/app_staging\/tables\/accounts(?:\?.*)?$/.test(url) && method === "GET") {
      return Promise.resolve(
        jsonResponse({
          database: "app_staging",
          table: "accounts",
          system_schema: false,
          generated_at: "2026-01-01T00:00:00Z",
          info: {
            available: true,
            type: "BASE TABLE",
            engine: "InnoDB",
            approximate_row_count: 3,
            data_length_bytes: 100,
            index_length_bytes: 50,
            auto_increment: 4,
            created_at: null,
            updated_at: null,
            collation: "utf8mb4_0900_ai_ci",
            comment: null
          },
          columns: {
            available: true,
            truncated: false,
            rows: [
              {
                name: "id",
                column_type: "bigint",
                data_type: "bigint",
                nullable: false,
                key: "PRI",
                default: null,
                extra: "auto_increment",
                character_max_length: null,
                numeric_precision: 20,
                numeric_scale: 0,
                comment: null
              },
              {
                name: "name",
                column_type: "varchar(255)",
                data_type: "varchar",
                nullable: true,
                key: null,
                default: null,
                extra: null,
                character_max_length: 255,
                numeric_precision: null,
                numeric_scale: null,
                comment: null
              }
            ]
          },
          indexes: { available: true, truncated: false, rows: [{ name: "PRIMARY", unique: true, type: "BTREE", columns: ["id"] }] },
          foreign_keys: { available: true, truncated: false, rows: [] }
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema\/app_staging\/query_builder/.test(url) && method === "GET") {
      const params = new URLSearchParams(url.split("?")[1] || "")
      const spec = JSON.parse(params.get("spec") || "{}")
      return Promise.resolve(
        jsonResponse({
          available: true,
          statement: `SELECT ... FROM \`${spec.table}\` LIMIT ${spec.limit ?? 100}`,
          read_only: true,
          columns: ["id", "email"],
          rows: [[1, "grace@example.com"]],
          row_count: 1,
          truncated: false,
          duration_ms: 1,
          generated_at: "2026-01-01T00:00:00Z",
          filter_schema: [
            {
              field: "users.id",
              label: "Users: Id",
              bucket: "number",
              operators: ["equals", "not_equals", "greater_than", "less_than", "between", "is_set", "is_unset"]
            }
          ],
          filter: params.get("q") ? { and: [] } : null
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema\/app_staging\/tables\/users\/content/.test(url) && method === "GET") {
      const params = new URLSearchParams(url.split("?")[1] || "")
      const oversized = options.widePreview && params.get("offset") === "2"
      return Promise.resolve(
        jsonResponse({
          available: true,
          statement: "SELECT * FROM `app_staging`.`users` LIMIT 51 OFFSET 0",
          read_only: true,
          columns: ["id", "email"],
          rows: oversized
            ? []
            : [
                [1, "grace@example.com"],
                [2, "ada@example.com"]
              ],
          row_count: oversized ? 0 : 2,
          truncated: Boolean(options.widePreview),
          duration_ms: 3,
          generated_at: "2026-01-01T00:00:00Z",
          filter_schema: [
            { field: "id", label: "Id", bucket: "number", operators: ["equals", "not_equals", "greater_than", "less_than", "between", "is_set", "is_unset"] },
            {
              field: "email",
              label: "Email",
              bucket: "string",
              operators: [
                "contains",
                "does_not_contain",
                "starts_with",
                "does_not_start_with",
                "ends_with",
                "does_not_end_with",
                "equals",
                "not_equals",
                "is_set",
                "is_unset"
              ]
            }
          ],
          filter: params.get("q") ? { and: [] } : null,
          page: Number(params.get("page")) || 1,
          per_page: 50,
          has_more: Boolean(options.widePreview && !oversized),
          next_offset: options.widePreview && !oversized ? 2 : undefined
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/schema\/app_staging\/tables\/accounts\/content/.test(url) && method === "GET") {
      const params = new URLSearchParams(url.split("?")[1] || "")
      return Promise.resolve(
        jsonResponse({
          available: true,
          statement: "SELECT * FROM `app_staging`.`accounts` LIMIT 51 OFFSET 0",
          read_only: true,
          columns: ["id", "name"],
          rows: [
            [1, "Acme"],
            [2, "Umbrella"]
          ],
          row_count: 2,
          truncated: false,
          duration_ms: 3,
          generated_at: "2026-01-01T00:00:00Z",
          filter_schema: [
            { field: "id", label: "Id", bucket: "number", operators: ["equals", "not_equals", "greater_than", "less_than", "between", "is_set", "is_unset"] },
            {
              field: "name",
              label: "Name",
              bucket: "string",
              operators: [
                "contains",
                "does_not_contain",
                "starts_with",
                "does_not_start_with",
                "ends_with",
                "does_not_end_with",
                "equals",
                "not_equals",
                "is_set",
                "is_unset"
              ]
            }
          ],
          filter: params.get("q") ? { and: [] } : null,
          page: Number(params.get("page")) || 1,
          per_page: 50,
          has_more: false
        })
      )
    }
    if (/\/api\/v1\/app\/admin\/mysql_connections\/\d+\/query$/.test(url) && method === "POST") {
      if (options.statementSummariesUnavailable && querySql(body)?.includes("events_statements_summary_by_digest")) {
        return Promise.resolve(
          jsonResponse({
            available: false,
            statement: querySql(body),
            read_only: true,
            duration_ms: 1,
            generated_at: "2026-01-01T00:00:00Z",
            error: { class: "Mysql2::Error", message: "SELECT command denied" }
          })
        )
      }
      return Promise.resolve(
        jsonResponse({
          available: true,
          statement: body?.mysql_query?.sql,
          read_only: true,
          columns: ["id"],
          rows: [[1]],
          row_count: 1,
          truncated: false,
          duration_ms: 2,
          generated_at: "2026-01-01T00:00:00Z"
        })
      )
    }

    throw new Error(`Unhandled fetch: ${method} ${url}`)
  }) as typeof window.fetch)

  return { calls, fetchSpy }
}

function renderConnections(initialEntry = "/db_browser", client = new QueryClient({ defaultOptions: { queries: { retry: false } } })) {
  return render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[initialEntry]}>
          <MysqlConnections />
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
}

describe("MysqlConnections", () => {
  beforeEach(() => {
    window.localStorage.clear()
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it.each([
    ["create", "Add connection"],
    ["edit", "Edit connection"],
    ["remove", /Delete connection/],
    ["choose_database", /Choose database/],
    ["choose_table", /Choose table/],
    ["build", /Build query/]
  ] as const)("handles the %s action on the protected screen", async (action, name) => {
    const { calls } = setupFetchMock()
    renderConnections(`/db_browser#action=${action}&id=1&engine=mysql&revision=2026-01-01T00:00:00Z`)
    const dialog = await screen.findByRole("dialog", { name })
    if (action === "build") {
      fireEvent.click(await within(dialog).findByText("app_staging"))
      fireEvent.click(await within(dialog).findByText("accounts"))
      expect(await screen.findByRole("tab", { name: "Query Builder" })).toHaveAttribute("aria-selected", "true")
    } else {
      fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
      expect(screen.queryByRole("dialog")).toBeNull()
    }
    expect(calls.some((call) => call.method === "DELETE")).toBe(false)
  })

  it("opens the SQL editor without executing palette input and rejects stale profiles", async () => {
    const { calls } = setupFetchMock()
    const page = renderConnections("/db_browser#action=execute&id=1&engine=mysql&revision=2026-01-01T00:00:00Z&sql=ignored")
    expect(await screen.findByLabelText("SQL statement")).not.toHaveValue("ignored")
    expect(calls.some((call) => call.method === "POST")).toBe(false)
    fireEvent.change(screen.getByLabelText("SQL statement"), { target: { value: "SELECT 1" } })
    fireEvent.click(screen.getByRole("button", { name: "Run query" }))
    await screen.findByText("1 rows in 2ms")
    const review = { engine: "mysql", revision: "2026-01-01T00:00:00Z" }
    expect(calls.find((call) => call.url.endsWith("/query"))?.body).toMatchObject({ ...review, mysql_query: { sql: "SELECT 1" } })
    const schema = calls.find((call) => call.url.includes("/schema"))!
    expect(Object.fromEntries(new URL(schema.url, window.location.origin).searchParams)).toMatchObject(review)
    page.unmount()
    renderConnections("/db_browser#action=remove&id=1&engine=mysql&revision=old")
    expect(await screen.findByText(/no longer available/)).toBeInTheDocument()
    expect(screen.queryByRole("dialog")).toBeNull()
  })

  it("closes the reviewed editor when a refresh replaces its destination", async () => {
    const profiles = [stagingConnection()]
    const { calls } = setupFetchMock(profiles)
    const client = new QueryClient()
    renderConnections("/db_browser#action=execute&id=1&engine=mysql&revision=2026-01-01T00:00:00Z", client)
    fireEvent.change(await screen.findByLabelText("SQL statement"), { target: { value: "SELECT 1" } })
    profiles[0] = stagingConnection({ host: "replacement.example", updated_at: "2026-01-02T00:00:00Z" })
    await client.invalidateQueries()
    expect(await screen.findByText(/no longer available/)).toBeVisible()
    expect(screen.queryByLabelText("SQL statement")).toBeNull()
    expect(calls.some((call) => call.method === "POST")).toBe(false)
  })

  it("lists connections without ever rendering a password", async () => {
    setupFetchMock()
    renderConnections()

    expect(screen.getByRole("main", { name: "DB Browser" })).toBeVisible()
    expect(await screen.findByText("Staging")).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Connection" })).toHaveAttribute("scope", "col")
    expect(screen.getByRole("columnheader", { name: "Actions" })).toHaveAttribute("scope", "col")

    const row = screen.getByRole("row", { name: /Staging/ })
    expect(row).not.toBeNull()
    expect(within(row).getByRole("button", { name: "Connect" })).toBeInTheDocument()
    expect(within(row).getByRole("button", { name: "Test" })).toBeInTheDocument()
    expect(within(row).getByRole("button", { name: "Edit" })).toBeInTheDocument()
    expect(within(row).getByRole("button", { name: "Delete" })).toBeInTheDocument()
    expect(screen.getByText("db.staging.internal:3306")).toBeInTheDocument()
    expect(screen.getByText("Set")).toBeInTheDocument()
    expect(document.body.textContent).not.toContain("hunter2")
  })

  it("shows the empty state when there are no connections", async () => {
    setupFetchMock([])
    renderConnections()

    expect(await screen.findByText("No connections yet. Add one to get started.")).toBeInTheDocument()
    expect(within(screen.getByRole("table")).queryByRole("cell")).not.toBeInTheDocument()
  })

  it("renders connections with shared sortable and configurable table controls", async () => {
    setupFetchMock([
      stagingConnection({ id: 1, label: "Staging", host: "db.staging.internal" }),
      stagingConnection({ id: 2, label: "Production", host: "db.production.internal" })
    ])
    renderConnections()

    await screen.findByText("Production")
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()

    let rows = screen.getAllByRole("row")
    expect(rows[1]).toHaveTextContent("Production")
    expect(rows[2]).toHaveTextContent("Staging")

    fireEvent.click(screen.getByRole("button", { name: "Connection" }))

    await waitFor(() => {
      rows = screen.getAllByRole("row")
      expect(rows[1]).toHaveTextContent("Staging")
      expect(rows[2]).toHaveTextContent("Production")
    })

    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    expect(screen.getByLabelText("Connection")).toBeChecked()
    expect(screen.getByLabelText("Database")).toBeChecked()
    expect(screen.getByLabelText("Access")).toBeChecked()
    expect(screen.getByLabelText("Created")).not.toBeChecked()
    expect(screen.getByLabelText("Updated")).not.toBeChecked()
    expect(screen.getByRole("button", { name: "Move Database down" })).toBeInTheDocument()
  })

  it("groups connection metadata and shows icon-only actions with tooltips", async () => {
    setupFetchMock()
    renderConnections()

    const row = await screen.findByRole("row", { name: /Staging/ })
    expect(within(row).getByText("db.staging.internal:3306")).toBeInTheDocument()
    expect(within(row).getByText("app")).toBeInTheDocument()
    expect(within(row).getByText("staging")).toBeInTheDocument()

    for (const name of ["Connect", "Test", "Edit", "Delete"]) {
      const button = within(row).getByRole("button", { name })
      expect(button).toHaveAttribute("title", name)
      expect(button).toHaveTextContent(/^$/)
    }
  })

  it("filters connections through structured FilterBar fields", async () => {
    const q = encodeFilterTree({
      and: [
        { field: "host", op: "contains", value: "production" },
        { field: "allow_writes", op: "is", value: "true" },
        { field: "created_at", op: "after", value: "2026-01-15" }
      ]
    })
    setupFetchMock([
      stagingConnection({ id: 1, label: "Staging", host: "db.staging.internal", allow_writes: false, created_at: "2026-01-01T00:00:00Z" }),
      stagingConnection({ id: 2, label: "Production", host: "db.production.internal", allow_writes: true, created_at: "2026-02-01T00:00:00Z" })
    ])
    renderConnections(`/db_browser?q=${q}`)

    const table = await screen.findByRole("table")
    expect(within(table).getByText("Production")).toBeInTheDocument()
    expect(within(table).queryByText("Staging")).not.toBeInTheDocument()
    expect(screen.getByText("1 of 2 connections")).toBeInTheDocument()
  })

  it("creates a connection from the add modal", async () => {
    const { calls } = setupFetchMock([])
    renderConnections()

    await screen.findByText("No connections yet. Add one to get started.")
    fireEvent.click(screen.getByRole("button", { name: "Add" }))

    fireEvent.change(await screen.findByLabelText("Label"), { target: { value: "Prod" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "db.prod.internal" } })
    fireEvent.change(screen.getByLabelText("Username"), { target: { value: "app" } })
    fireEvent.change(screen.getByLabelText("Password"), { target: { value: "hunter2" } })
    fireEvent.click(screen.getByRole("button", { name: "Add connection" }))

    expect(await screen.findByText("Prod")).toBeInTheDocument()
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expect(await screen.findByText('Connection "Prod" added.')).toBeInTheDocument()
    expect(document.body.textContent).not.toContain("hunter2")
    expect(calls.find((call) => call.method === "POST" && call.url === "/api/v1/app/admin/mysql_connections")?.body).toEqual({
      mysql_connection: {
        label: "Prod",
        host: "db.prod.internal",
        port: 3306,
        username: "app",
        default_database: "",
        agentic_access_enabled: false,
        allow_writes: false,
        password: "hunter2",
        credential_scope_type: "user"
      }
    })
  })

  it("tests and saves a read-only PostgreSQL URL with verified TLS alongside MySQL", async () => {
    const { calls } = setupFetchMock()
    renderConnections()
    await screen.findByText("MySQL")
    fireEvent.click(screen.getByRole("button", { name: "Add" }))
    fireEvent.change(await screen.findByLabelText("Engine"), { target: { value: "postgresql" } })
    expect(screen.getByLabelText("Port")).toHaveValue(5432)
    expect(screen.getByLabelText("Default database")).toBeRequired()
    expect(screen.queryByLabelText("Allow write queries")).toBeNull()
    expect(screen.getByText(/TLS verifies/)).toBeInTheDocument()
    const url = screen.getByLabelText("Connection URL")
    expect(url).toHaveAttribute("type", "password")
    fireEvent.change(url, { target: { value: "postgres://reader:private%40value@reports/sales?sslmode=disable" } })
    expect(url).toHaveValue("")
    fireEvent.change(screen.getByLabelText("Schema"), { target: { value: "orders" } })
    fireEvent.change(screen.getByLabelText("Search path"), { target: { value: "sales,public" } })
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Test" }))
    await screen.findByText("Connection failed: Access denied")
    fireEvent.click(screen.getByRole("button", { name: "Add connection" }))
    await screen.findByText('Connection "sales" added.')
    const requests = calls.filter((call) => call.method === "POST")
    expect(requests.map(({ url }) => url)).toEqual(expect.arrayContaining(["/api/v1/app/admin/mysql_connections/test", "/api/v1/app/admin/mysql_connections"]))
    for (const request of requests) {
      expect(request.body?.mysql_connection).toMatchObject({
        engine: "postgresql",
        default_database: "sales",
        default_schema: "orders",
        search_path: ["sales", "public"],
        tls_mode: "verify_full",
        password: "private@value",
        allow_writes: false
      })
    }
    expect(document.body.textContent).not.toContain("private@value")
    const row = await screen.findByRole("row", { name: /PostgreSQL/ })
    const copy = vi.fn().mockResolvedValue(undefined)
    stubClipboardWriteText(copy)
    fireEvent.click(within(row).getByRole("button", { name: "Copy 2 to clipboard" }))
    expect(copy).toHaveBeenCalledWith("2")
    fireEvent.click(within(row).getByRole("button", { name: "Edit" }))
    expect(within(screen.getByRole("dialog")).getByRole("button", { name: "Copy 2 to clipboard" })).toBeVisible()
    expect(screen.getByLabelText("Engine")).toBeDisabled()
    expect(screen.getByLabelText("Password")).toHaveValue("")
  })

  it("fills the add modal fields from a mysql2 connection URL", async () => {
    const { calls } = setupFetchMock([])
    renderConnections()

    await screen.findByText("No connections yet. Add one to get started.")
    fireEvent.click(screen.getByRole("button", { name: "Add" }))

    fireEvent.change(await screen.findByLabelText("Connection URL"), {
      target: {
        value: "mysql2://root:hunter2@orders-mysql.orders-production.svc.cluster.local:3306/orders_production"
      }
    })

    expect(screen.getByLabelText("Connection URL")).toHaveValue("")
    expect(screen.getByLabelText("Label")).toHaveValue("orders_production")
    expect(screen.getByLabelText("Host")).toHaveValue("orders-mysql.orders-production.svc.cluster.local")
    expect(screen.getByLabelText("Port")).toHaveValue(3306)
    expect(screen.getByLabelText("Username")).toHaveValue("root")
    expect(screen.getByLabelText("Password")).toHaveValue("hunter2")
    expect(screen.getByLabelText("Default database (optional)")).toHaveValue("orders_production")

    fireEvent.click(screen.getByRole("button", { name: "Add connection" }))

    expect(await screen.findByText('Connection "orders_production" added.')).toBeInTheDocument()
    expect(calls.find((call) => call.method === "POST" && call.url === "/api/v1/app/admin/mysql_connections")?.body).toEqual({
      mysql_connection: {
        label: "orders_production",
        host: "orders-mysql.orders-production.svc.cluster.local",
        port: 3306,
        username: "root",
        default_database: "orders_production",
        agentic_access_enabled: false,
        allow_writes: false,
        password: "hunter2",
        credential_scope_type: "user"
      }
    })
  })

  it("does not crash or fill fields from a malformed connection URL", async () => {
    setupFetchMock([])
    renderConnections()

    await screen.findByText("No connections yet. Add one to get started.")
    fireEvent.click(screen.getByRole("button", { name: "Add" }))

    fireEvent.change(await screen.findByLabelText("Connection URL"), {
      target: { value: "mysql2://root:bad%@host:3306/%E0%A4%A" }
    })

    expect(screen.getByLabelText("Connection URL")).toHaveValue("")
    expect(screen.getByLabelText("Label")).toHaveValue("")
    expect(screen.getByLabelText("Host")).toHaveValue("")
    expect(screen.getByLabelText("Port")).toHaveValue(3306)
    expect(screen.getByLabelText("Username")).toHaveValue("")
    expect(screen.getByLabelText("Password")).toHaveValue("")
    expect(screen.getByLabelText("Default database (optional)")).toHaveValue("")
  })

  it("wires add-form labels, help text, and pending state through Form primitives", async () => {
    let finishCreate: (() => void) | undefined
    const createDelay = new Promise<void>((resolve) => {
      finishCreate = resolve
    })
    setupFetchMock([], { createDelay })
    renderConnections()

    fireEvent.click(await screen.findByRole("button", { name: "Add" }))

    const label = await screen.findByLabelText("Label")
    expect(label).toHaveAccessibleName("Label")

    const agenticAccess = screen.getByLabelText("Allow agentic query access")
    const agenticHint = screen.getByText(
      "Lets workflow and chat agents browse this connection's schema and run queries against it (read-only unless write access is also allowed)."
    )
    expect(agenticAccess).toHaveAccessibleDescription(agenticHint.textContent!)

    const allowWrites = screen.getByLabelText("Allow write queries")
    const writesHint = screen.getByText(
      "By default this connection is read-only and rejects any non-SELECT statement. Enable to allow INSERT/UPDATE/DELETE and other writes from the Query tab."
    )
    expect(allowWrites).toHaveAccessibleDescription(writesHint.textContent!)

    fireEvent.change(label, { target: { value: "Prod" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "db.prod.internal" } })
    fireEvent.change(screen.getByLabelText("Username"), { target: { value: "app" } })
    fireEvent.change(screen.getByLabelText("Password"), { target: { value: "hunter2" } })
    fireEvent.click(screen.getByRole("button", { name: "Add connection" }))

    expect(await screen.findByRole("button", { name: "Adding…" })).toBeDisabled()
    finishCreate?.()
    expect(await screen.findByText("Prod")).toBeInTheDocument()
  })

  it("announces create errors as alerts", async () => {
    setupFetchMock([], { createError: true })
    renderConnections()

    fireEvent.click(await screen.findByRole("button", { name: "Add" }))

    fireEvent.change(await screen.findByLabelText("Label"), { target: { value: "Prod" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "db.prod.internal" } })
    fireEvent.change(screen.getByLabelText("Username"), { target: { value: "app" } })
    fireEvent.change(screen.getByLabelText("Password"), { target: { value: "hunter2" } })
    fireEvent.click(screen.getByRole("button", { name: "Add connection" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Host can't be blank")
  })

  it.each([true, false])("requires a password for MySQL endpoint changes with legacy_credentials=%s", async (legacy) => {
    const { calls } = setupFetchMock([stagingConnection({ engine: "mysql", legacy_credentials: legacy })])
    renderConnections()
    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    const dialog = within(await screen.findByRole("dialog"))
    const password = dialog.getByLabelText("Password")
    const host = dialog.getByLabelText("Host")
    expect(password).not.toBeRequired()
    fireEvent.change(host, { target: { value: "new.example.com" } })
    expect(password).toBeRequired()
    fireEvent.click(dialog.getByRole("button", { name: "Save" }))
    expect(calls.some((call) => call.method === "PATCH")).toBe(false)
    fireEvent.change(host, { target: { value: "db.staging.internal" } })
    expect(password).not.toBeRequired()
    fireEvent.change(dialog.getByLabelText("Port"), { target: { value: "3307" } })
    expect(password).toBeRequired()
  })

  it("edits a connection in a modal without pre-filling the stored password", async () => {
    setupFetchMock()
    renderConnections()

    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))

    const dialog = await screen.findByRole("dialog")
    expect(within(dialog).getByText("Edit connection")).toBeInTheDocument()
    const passwordInput = within(dialog).getByLabelText("Password", { exact: false }) as HTMLInputElement
    expect(passwordInput.value).toBe("")

    fireEvent.change(within(dialog).getByLabelText("Label"), { target: { value: "Staging (renamed)" } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Save" }))

    expect(await screen.findByText("Staging (renamed)")).toBeInTheDocument()
    expect(await screen.findByText('Connection "Staging (renamed)" updated.')).toBeInTheDocument()
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("deletes a connection after confirmation", async () => {
    setupFetchMock()
    renderConnections()

    fireEvent.click(await screen.findByRole("button", { name: "Delete" }))

    const dialog = await screen.findByRole("dialog", { name: /Delete connection "Staging".*cannot be undone/ })
    fireEvent.click(within(dialog).getByRole("button", { name: "Confirm" }))
    await waitFor(() => expect(dialog).not.toBeInTheDocument())
    await waitFor(() => expect(screen.queryByText("Staging")).not.toBeInTheDocument())
    expect(await screen.findByText("No connections yet. Add one to get started.")).toBeInTheDocument()
  })

  it("does not delete when the confirmation is dismissed", async () => {
    const { calls } = setupFetchMock()
    renderConnections()

    fireEvent.click(await screen.findByRole("button", { name: "Delete" }))

    const dialog = await screen.findByRole("dialog", { name: /Delete connection "Staging".*cannot be undone/ })
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    await waitFor(() => expect(dialog).not.toBeInTheDocument())
    await waitFor(() => expect(screen.getByText("Staging")).toBeInTheDocument())
    expect(calls.some((call) => call.method === "DELETE")).toBe(false)
  })

  it("tests an existing connection and reports success", async () => {
    setupFetchMock()
    renderConnections()

    const row = await screen.findByRole("row", { name: /Staging/ })
    fireEvent.click(within(row).getByRole("button", { name: "Test" }))

    expect(await within(row).findByText("Connection succeeded.")).toBeInTheDocument()
  })

  describe("mobile connections list", () => {
    const originalMatchMedia = Object.getOwnPropertyDescriptor(window, "matchMedia")

    afterEach(() => {
      if (originalMatchMedia) {
        Object.defineProperty(window, "matchMedia", originalMatchMedia)
      } else {
        Reflect.deleteProperty(window, "matchMedia")
      }
    })

    function mockMobileViewport() {
      Object.defineProperty(window, "matchMedia", {
        configurable: true,
        writable: true,
        value: vi.fn((query: string) => ({
          matches: false,
          media: query,
          onchange: null,
          addEventListener: vi.fn(),
          removeEventListener: vi.fn(),
          addListener: vi.fn(),
          removeListener: vi.fn(),
          dispatchEvent: vi.fn()
        }))
      })
    }

    it("renders a single-column card per connection instead of a table", async () => {
      mockMobileViewport()
      setupFetchMock()
      renderConnections()

      expect(await screen.findByText("Staging")).toBeInTheDocument()
      expect(screen.queryByRole("table")).not.toBeInTheDocument()
      expect(screen.getByText("db.staging.internal:3306")).toBeInTheDocument()
      expect(screen.getByText("app")).toBeInTheDocument()
      expect(screen.getByText("staging")).toBeInTheDocument()
      expect(screen.getByText("Set")).toBeInTheDocument()
      expect(screen.getByText("Disabled")).toBeInTheDocument()
      expect(screen.getByText("Read-only")).toBeInTheDocument()

      const card = screen.getByRole("article")
      expect(within(card).getByRole("button", { name: "Copy 1 to clipboard" })).toBeVisible()
      expect(within(card).getByRole("button", { name: "Connect" })).toBeInTheDocument()
      expect(within(card).getByRole("button", { name: "Test" })).toBeInTheDocument()
      expect(within(card).getByRole("button", { name: "Edit" })).toBeInTheDocument()
      expect(within(card).getByRole("button", { name: "Delete" })).toBeInTheDocument()
    })

    it("still browses into the schema explorer from the card's Connect button", async () => {
      mockMobileViewport()
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))

      expect(await screen.findByText("Browsing Staging")).toBeInTheDocument()
    })

    it("opens the same edit modal from the card's Edit button", async () => {
      mockMobileViewport()
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Edit" }))

      const dialog = await screen.findByRole("dialog")
      expect(within(dialog).getByText("Edit connection")).toBeInTheDocument()

      fireEvent.change(within(dialog).getByLabelText("Label"), { target: { value: "Staging (renamed)" } })
      fireEvent.click(within(dialog).getByRole("button", { name: "Save" }))

      expect(await screen.findByText("Staging (renamed)")).toBeInTheDocument()
    })

    it("shows the empty state as a single message instead of a table row", async () => {
      mockMobileViewport()
      setupFetchMock([])
      renderConnections()

      expect(await screen.findByText("No connections yet. Add one to get started.")).toBeInTheDocument()
      expect(screen.queryByRole("table")).not.toBeInTheDocument()
    })
  })

  describe("schema browsing", () => {
    it("opens a PostgreSQL schema link without switching the configured database", async () => {
      setupFetchMock([
        stagingConnection(),
        stagingConnection({ id: 2, engine: "postgresql", label: "Reports", default_database: "sales", default_schema: "public" })
      ])
      renderConnections("/db_browser?connection_id=2&schema=app_staging&table=accounts&tab=structure")
      expect(await screen.findByText("app_staging.accounts")).toBeInTheDocument()
      expect(screen.getByText("PostgreSQL · Database · sales · Schema · public · Read-only")).toBeInTheDocument()
      expect(screen.getByRole("navigation", { name: "Schemas and tables" })).toBeInTheDocument()
    })

    it("opens a linked connection without requiring a table selection", async () => {
      setupFetchMock()
      renderConnections("/db_browser?connection_id=1")

      expect(await screen.findByText("Browsing Staging")).toBeInTheDocument()
      expect(await screen.findByText("app_staging")).toBeInTheDocument()
      expect(screen.queryByText("app_staging.accounts")).not.toBeInTheDocument()
    })

    it("opens a linked connection and selects the referenced table structure", async () => {
      const { calls } = setupFetchMock()
      renderConnections("/db_browser?connection_id=1&database=app_staging&table=accounts&tab=structure")

      expect(await screen.findByText("Browsing Staging")).toBeInTheDocument()
      expect(await screen.findByText("app_staging.accounts")).toBeInTheDocument()
      expect(screen.getByRole("tab", { name: "Structure" })).toHaveAttribute("aria-selected", "true")
      expect(calls.some((call) => call.url.includes("/schema/app_staging/tables/accounts"))).toBe(true)
    })

    it("lists databases (including system schemas) and shows the table's Content grid by default", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))

      expect(await screen.findByText("Browsing Staging")).toBeInTheDocument()
      expect(screen.getByRole("main", { name: "DB Browser" })).toBeVisible()
      expect(screen.getByRole("tab", { name: "Browse" })).toHaveAttribute("aria-selected", "true")

      expect(await screen.findByText("app_staging")).toBeInTheDocument()
      expect(screen.getByText("information_schema")).toBeInTheDocument()
      expect(screen.getByText("System")).toBeInTheDocument()

      const schemaTree = screen.getByRole("navigation", { name: "Databases and tables" })
      fireEvent.click(within(schemaTree).getByRole("button", { name: "app_staging" }))
      fireEvent.click(await screen.findByText("users"))

      expect(await screen.findByText("grace@example.com")).toBeInTheDocument()
      expect(screen.getByText("ada@example.com")).toBeInTheDocument()

      const contentTab = screen.getByRole("tab", { name: "Content" })
      expect(contentTab).toHaveAttribute("aria-selected", "true")
      expect(screen.getByRole("region", { name: "Table content" })).toBeVisible()
    })

    it("continues a short preview at its actual offset and can go back from an oversized row", async () => {
      const { calls } = setupFetchMock([stagingConnection({ engine: "postgresql" })], { widePreview: true })
      renderConnections("/db_browser")
      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")
      fireEvent.click(screen.getByRole("button", { name: "Next" }))
      expect(await screen.findByText(/first row exceeds the preview limit/)).toBeInTheDocument()
      expect(calls.some(({ url }) => url.includes("/tables/users/content") && url.includes("offset=2"))).toBe(true)
      expect(screen.getByRole("button", { name: "Next" })).toBeDisabled()
      fireEvent.click(screen.getByRole("button", { name: "Previous" }))
      expect(await screen.findByText("grace@example.com")).toBeInTheDocument()
      expect(screen.getByText("Page 1")).toBeInTheDocument()
    })

    it("keeps table filtering and sorting server-backed while showing dashboard-style sort indicators", async () => {
      const { calls } = setupFetchMock()
      renderConnections("/db_browser?q=eyJhbmQiOltdfQ")

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      const initialContentCall = calls.find((call) => call.url.includes("/tables/users/content"))
      expect(new URLSearchParams(initialContentCall?.url.split("?")[1] || "").get("q")).toBe(encodeFilterTree({ and: [] }))

      const idHeader = screen.getByRole("columnheader", { name: /id/ })
      expect(idHeader).toHaveAttribute("aria-sort", "none")

      fireEvent.click(within(idHeader).getByRole("button", { name: /id/ }))

      await waitFor(() => {
        const sortedCall = calls.find((call) => {
          const params = new URLSearchParams(call.url.split("?")[1] || "")
          return call.url.includes("/tables/users/content") && params.get("sort_by") === "id" && params.get("sort_dir") === "asc"
        })
        expect(sortedCall).toBeTruthy()
      })
      expect(screen.getByRole("columnheader", { name: /id/ })).toHaveAttribute("aria-sort", "ascending")
    })

    it("lets operators hide and reorder result columns from the selector", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      const contentRegion = screen.getByRole("region", { name: "Table content" })
      fireEvent.click(within(contentRegion).getByRole("button", { name: "Columns" }))
      fireEvent.click(within(contentRegion).getByLabelText("email"))

      expect(within(contentRegion).queryByRole("columnheader", { name: /email/ })).not.toBeInTheDocument()
      expect(within(contentRegion).queryByText("grace@example.com")).not.toBeInTheDocument()

      fireEvent.click(within(contentRegion).getByLabelText("email"))
      fireEvent.click(within(contentRegion).getByRole("button", { name: "Move email up" }))

      const headers = within(contentRegion)
        .getAllByRole("columnheader")
        .map((cell) => cell.textContent)
      expect(headers[0]).toContain("email")
      expect(headers[1]).toContain("id")
    })

    it("loads default visible columns when switching to a table with a different schema", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      const contentRegion = screen.getByRole("region", { name: "Table content" })
      fireEvent.click(within(contentRegion).getByRole("button", { name: "Columns" }))
      fireEvent.click(within(contentRegion).getByLabelText("email"))
      expect(within(contentRegion).queryByText("grace@example.com")).not.toBeInTheDocument()

      fireEvent.click(await screen.findByText("accounts"))

      const accountsRegion = screen.getByRole("region", { name: "Table content" })
      expect(await within(accountsRegion).findByText("Acme")).toBeInTheDocument()
      expect(within(accountsRegion).getByRole("columnheader", { name: /id/ })).toBeInTheDocument()
      expect(within(accountsRegion).getByRole("columnheader", { name: /name/ })).toBeInTheDocument()
    })

    it("reorders result columns by dragging headers", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      const contentRegion = screen.getByRole("region", { name: "Table content" })
      const idHeader = within(contentRegion).getByRole("columnheader", { name: /id/ })
      const emailHeader = within(contentRegion).getByRole("columnheader", { name: /email/ })
      const transfer = dataTransfer()

      fireEvent.dragStart(emailHeader, { dataTransfer: transfer })
      fireEvent.dragOver(idHeader, { dataTransfer: transfer })
      fireEvent.drop(idHeader, { dataTransfer: transfer })

      const headers = within(contentRegion)
        .getAllByRole("columnheader")
        .map((cell) => cell.textContent)
      expect(headers[0]).toContain("email")
      expect(headers[1]).toContain("id")

      const firstRowCells = within(contentRegion).getAllByRole("row")[1]
      expect(
        within(firstRowCells)
          .getAllByRole("cell")
          .map((cell) => cell.textContent)
      ).toEqual(["grace@example.com", "1"])
    })

    it("keeps the browser heading, tab bar and schema tree available together", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))

      const heading = await screen.findByRole("heading", { name: "Browsing Staging" })
      expect(heading).toBeVisible()
      expect(screen.getByRole("tab", { name: "Browse" })).toBeVisible()
      expect(await screen.findByRole("navigation", { name: "Databases and tables" })).toBeVisible()
    })

    it("keeps the results grid in the active content region", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      const contentTab = screen.getByRole("tab", { name: "Content" })
      expect(contentTab).toHaveAttribute("aria-selected", "true")
      const content = screen.getByRole("region", { name: "Table content" })
      const grid = within(content).getByRole("table")
      expect(within(grid).getByRole("cell", { name: "grace@example.com" })).toBeVisible()
    })

    it("switches to the Structure sub-tab to see columns and indexes", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      fireEvent.click(screen.getByRole("tab", { name: "Structure" }))

      expect(await screen.findByText("app_staging.users")).toBeInTheDocument()
      const columnsTable = screen.getByRole("table")
      expect(columnsTable).toBeVisible()
      expect(screen.getByRole("columnheader", { name: "Name" })).toHaveAttribute("scope", "col")
      expect(screen.getByRole("cell", { name: "id" })).toBeInTheDocument()
      expect(screen.getByRole("cell", { name: "email" })).toBeInTheDocument()
      expect(screen.getByText("PRIMARY", { exact: false })).toBeInTheDocument()
    })

    it("returns to the connection list", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      expect(await screen.findByText("Browsing Staging")).toBeInTheDocument()

      fireEvent.click(screen.getByRole("button", { name: "Back to connections" }))

      expect(await screen.findByText("db.staging.internal:3306")).toBeInTheDocument()
    })
  })

  describe("Query tab", () => {
    it("runs a raw SQL statement and shows the results grid", async () => {
      const { calls } = setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByRole("tab", { name: "Query" }))

      const queryRegion = screen.getByRole("region", { name: "SQL query" })
      expect(queryRegion).toBeVisible()

      fireEvent.change(screen.getByLabelText("SQL statement"), { target: { value: "SELECT * FROM users" } })
      fireEvent.click(screen.getByRole("button", { name: "Run query" }))

      expect(await screen.findByText("1 rows in 2ms")).toBeInTheDocument()
      const queryCall = calls.find((call) => call.method === "POST" && call.url.endsWith("/query"))
      expect(queryCall?.body).toEqual({ mysql_query: { sql: "SELECT * FROM users" } })
    })
  })

  describe("Query Builder tab", () => {
    it("auto-runs a default query for the selected table and shows the compiled SQL", async () => {
      setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")

      fireEvent.click(screen.getByRole("tab", { name: "Query Builder" }))

      expect(await screen.findByText("Compiled SQL")).toBeInTheDocument()
      expect(screen.getByRole("region", { name: "No-code query builder" })).toBeVisible()
      expect(await screen.findByText(/SELECT \.\.\. FROM `users`/)).toBeInTheDocument()
    })

    it("lets an operator add a join through a foreign key the schema explorer surfaced", async () => {
      const { calls } = setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")
      fireEvent.click(screen.getByRole("tab", { name: "Query Builder" }))
      await screen.findByText("Compiled SQL")

      fireEvent.click(screen.getByRole("button", { name: "Join" }))
      fireEvent.click(await screen.findByText("users.account_id → accounts.id"))

      expect(await screen.findByRole("button", { name: "Remove join" })).toBeInTheDocument()
      await waitFor(() => expect(calls.some((call) => call.url.includes("/schema/app_staging/tables/accounts"))).toBe(true))
    })

    it("compiles an aggregation/group-by summary spec into the query_builder request", async () => {
      const { calls } = setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByText("app_staging"))
      fireEvent.click(await screen.findByText("users"))
      await screen.findByText("grace@example.com")
      fireEvent.click(screen.getByRole("tab", { name: "Query Builder" }))
      await screen.findByText("Compiled SQL")

      fireEvent.click(screen.getByRole("button", { name: "Summarize" }))
      fireEvent.click(screen.getByRole("button", { name: "Add aggregation" }))

      await waitFor(() => {
        const call = calls.find(
          (c) => c.url.includes("/query_builder") && JSON.parse(new URLSearchParams(c.url.split("?")[1]).get("spec") || "{}").aggregations?.length
        )
        expect(call).toBeTruthy()
      })
    })
  })

  it("opens saved PostgreSQL profiles with read-only guidance and no MySQL diagnostics", async () => {
    setupFetchMock([stagingConnection({ engine: "postgresql" })])
    renderConnections()
    fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
    expect(await screen.findByText(/PostgreSQL · Browse schemas/)).toBeInTheDocument()
    expect(screen.queryByRole("tab", { name: "Live" })).toBeNull()
    fireEvent.click(screen.getByRole("tab", { name: "Query" }))
    expect(screen.getByText(/EXPLAIN ANALYZE/)).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("SQL statement"), { target: { value: "SELECT 1" } })
    fireEvent.click(screen.getByRole("button", { name: "Run query" }))
    expect((await screen.findByText(/1 rows in 2ms/)).textContent).toContain("PostgreSQL · Database · staging · Schema · Server default · Read-only")
  })

  describe("Live tab", () => {
    it("runs canned queries including Performance Schema statement summaries", async () => {
      const { calls } = setupFetchMock()
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByRole("tab", { name: "Live" }))

      const liveRegion = screen.getByRole("region", { name: "Live diagnostics" })
      expect(liveRegion).toBeVisible()

      await waitFor(() => expect(calls.some((call) => call.method === "POST" && call.url.endsWith("/query"))).toBe(true))
      expect(await screen.findByText("1 rows in 2ms")).toBeInTheDocument()

      fireEvent.click(screen.getByRole("tab", { name: "Global Status" }))

      const statusCall = await waitFor(() => {
        const found = calls.find((call) => querySql(call.body)?.includes("performance_schema.global_status"))
        expect(found).toBeTruthy()
        return found
      })
      expect(querySql(statusCall?.body)).toContain("performance_schema.global_status")

      fireEvent.click(screen.getByRole("tab", { name: "Statement Summaries" }))
      const digestCall = await waitFor(() => {
        const found = calls.find((call) => querySql(call.body)?.includes("events_statements_summary_by_digest"))
        expect(found).toBeTruthy()
        return found
      })
      expect(querySql(digestCall?.body)).toContain("SUM_TIMER_WAIT")
      expect(querySql(digestCall?.body)).toContain("AVG_TIMER_WAIT")
      expect(querySql(digestCall?.body)).not.toContain("slow_log")
    })

    it("shows a neutral empty state when statement summaries are unavailable", async () => {
      setupFetchMock([stagingConnection()], { statementSummariesUnavailable: true })
      renderConnections()

      fireEvent.click(await screen.findByRole("button", { name: "Connect" }))
      fireEvent.click(await screen.findByRole("tab", { name: "Live" }))
      fireEvent.click(screen.getByRole("tab", { name: "Statement Summaries" }))

      expect(await screen.findByText("Statement summaries are unavailable for this connection.")).toBeInTheDocument()
      expect(screen.getByText(/Performance Schema may be disabled/)).toBeInTheDocument()
      expect(screen.queryByRole("alert")).not.toBeInTheDocument()
      expect(screen.queryByText("SELECT command denied")).not.toBeInTheDocument()
    })
  })
})
