import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import type { MysqlSnapshot } from "../api/adminMysql"
import { AdminMysql } from "./AdminMysql"

describe("AdminMysql", () => {
  it("keeps the statement digests and slow SQL panels shrinkable so their tables scroll instead of overflowing the page", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(mysqlPayload())))

    renderRoute(<AdminMysql />)

    const digestsHeading = await screen.findByRole("heading", { name: "Statement digests" })
    const slowSqlHeading = await screen.findByRole("heading", { name: "Recent slow SQL" })

    // These headings live inside the two grid panels placed side by side at
    // the `xl` breakpoint (`grid xl:grid-cols-2`). Grid items default to
    // `min-width: auto`, so a wide table forces the whole grid track (and
    // the page) wider instead of letting the panel's own `overflow-auto`
    // table wrapper scroll internally. `min-w-0` on the panel is what makes
    // the internal scroll actually take effect.
    expect(digestsHeading.closest("section")).toHaveClass("min-w-0")
    expect(slowSqlHeading.closest("section")).toHaveClass("min-w-0")
  })

  it("hides idle (Sleep) threads by default and reveals them when the toggle is unchecked", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          mysqlPayload({
            process_list: [
              { id: 1, user: "app", host: "10.0.0.1:5000", database: "syrus_production", command: "Sleep", time_seconds: 12, state: null, info: null },
              {
                id: 2,
                user: "app",
                host: "10.0.0.2:5000",
                database: "syrus_production",
                command: "Query",
                time_seconds: 3,
                state: "executing",
                info: "SELECT 1"
              }
            ]
          })
        )
      )
    )

    renderRoute(<AdminMysql />)

    const toggle = await screen.findByLabelText("Hide idle threads (8)")
    expect(toggle).toBeChecked()

    expect(screen.queryByText("Sleep")).not.toBeInTheDocument()
    expect(screen.getByText("Query")).toBeInTheDocument()

    fireEvent.click(toggle)

    expect(toggle).not.toBeChecked()
    expect(await screen.findByText("Sleep")).toBeInTheDocument()
    expect(screen.getByText("Query")).toBeInTheDocument()
  })

  it("renders the process list with shared sortable and configurable table controls", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          mysqlPayload({
            process_list: [
              {
                id: 1,
                user: "app",
                host: "10.0.0.1:5000",
                database: "syrus_production",
                command: "Query",
                time_seconds: 12,
                state: "executing",
                info: "SELECT slow"
              },
              {
                id: 2,
                user: "app",
                host: "10.0.0.2:5000",
                database: "syrus_production",
                command: "Query",
                time_seconds: 3,
                state: "executing",
                info: "SELECT fast"
              }
            ]
          })
        )
      )
    )

    renderRoute(<AdminMysql />)

    const processHeading = await screen.findByRole("heading", { name: "Process list" })
    const processPanel = processHeading.closest("section") as HTMLElement
    expect(within(processPanel).getByRole("button", { name: "Columns" })).toBeInTheDocument()

    fireEvent.click(within(processPanel).getByRole("button", { name: "Time" }))

    await waitFor(() => {
      const rows = within(processPanel).getAllByRole("row")
      expect(rows[1]).toHaveTextContent("SELECT fast")
      expect(rows[2]).toHaveTextContent("SELECT slow")
    })

    fireEvent.click(within(processPanel).getByRole("button", { name: "Columns" }))
    expect(within(processPanel).getByLabelText("Command")).toBeChecked()
    expect(within(processPanel).getByRole("button", { name: "Move Command down" })).toBeInTheDocument()
  })

  it("reviews a selected thread and sends its revision only after confirmation", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (String(url).includes("review_thread=")) return jsonResponse({ process: { id: 12, info: "SELECT ?" } })
      if (init?.method === "POST") return jsonResponse({ killed: true, thread_id: 12 })
      return jsonResponse(mysqlPayload())
    })
    renderRoute(<AdminMysql />, "/admin/mysql#terminate=12&revision=checked")
    fireEvent.click(await screen.findByRole("button", { name: "Terminate query" }))
    const dialog = await screen.findByRole("dialog")
    expect(fetchSpy.mock.calls.some(([, init]) => init?.method === "POST")).toBe(false)
    fireEvent.click(within(dialog).getByRole("button", { name: "Confirm" }))
    expect(await screen.findByText("Killed query for thread 12.")).toBeInTheDocument()
    expect(JSON.parse(String(fetchSpy.mock.calls.find(([, init]) => init?.method === "POST")?.[1]?.body))).toEqual({ thread_id: 12, revision: "checked" })
  })

  it("opens the shared confirm dialog before killing the current query", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/admin/mysql/kill_query" && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ killed: true, thread_id: 2 }))
      }
      return Promise.resolve(
        jsonResponse(
          mysqlPayload({
            process_list: [
              {
                id: 2,
                user: "app",
                host: "10.0.0.2:5000",
                database: "syrus_production",
                command: "Query",
                time_seconds: 3,
                state: "executing",
                info: "SELECT 1"
              }
            ]
          })
        )
      )
    })

    renderRoute(<AdminMysql />)

    fireEvent.click(await screen.findByRole("button", { name: "Kill query" }))

    const dialog = await screen.findByRole("dialog", { name: /Kill current query for MySQL thread 2/ })
    const killRequests = () => fetchSpy.mock.calls.filter(([path]) => String(path).endsWith("/kill_query"))
    expect(killRequests()).toHaveLength(0)
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(killRequests()).toHaveLength(0)

    fireEvent.click(screen.getByRole("button", { name: "Kill query" }))
    const confirm = within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" })
    expect(confirm).toHaveClass("bg-danger")
    fireEvent.click(confirm)
    expect(await screen.findByText("Killed query for thread 2.")).toBeInTheDocument()
    expect(killRequests()).toHaveLength(1)
    const [, request] = killRequests()[0]
    expect(request?.method).toBe("POST")
    expect(JSON.parse(String(request?.body))).toMatchObject({ thread_id: 2 })
  })
})

function renderRoute(children: ReactNode, entry = "/app-shell/admin/mysql") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[entry]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}

function mysqlPayload(overrides: Partial<MysqlSnapshot> = {}) {
  return { ...baseMysqlPayload(), ...overrides }
}

function baseMysqlPayload(): MysqlSnapshot {
  return {
    available: true,
    generated_at: "2026-08-27T12:00:00Z",
    adapter: "mysql2",
    database: "syrus_production",
    connection_summary: {
      threads_connected: 10,
      threads_running: 2,
      max_used_connections: 20,
      max_connections: 200,
      sleeping_connections: 8,
      aborted_connects: 0,
      max_connection_errors: 0,
      wait_timeout: 28800,
      interactive_timeout: 28800
    },
    variables: {
      version: "8.0.36",
      max_connections: 200,
      innodb_buffer_pool_size: "1073741824",
      innodb_redo_log_capacity: "104857600",
      innodb_flush_log_at_trx_commit: 1,
      sync_binlog: 1,
      slow_query_log: "ON",
      log_output: "TABLE",
      long_query_time: "1.000000",
      performance_schema: "ON"
    },
    status: {
      Slow_queries: 3,
      Created_tmp_tables: 100,
      Created_tmp_disk_tables: 1,
      Handler_commit: 1000,
      Handler_rollback: 2,
      Innodb_row_lock_current_waits: 0,
      Innodb_row_lock_waits: 5,
      Innodb_row_lock_time: 42,
      Innodb_data_fsyncs: 200,
      Innodb_os_log_fsyncs: 300,
      Innodb_log_waits: 0
    },
    process_list: [{ id: 1, user: "app", host: "10.0.0.1:5000", database: "syrus_production", command: "Sleep", time_seconds: 12, state: null, info: null }],
    statement_digests: {
      available: true,
      rows: [
        {
          schema_name: "syrus_production",
          digest_text: "SELECT `jobs` . * FROM `jobs` WHERE `jobs` . `state` = ?",
          count: 54392498,
          total_seconds: 24831.6,
          avg_seconds: 0.001,
          max_seconds: 215.0,
          rows_sent: 1,
          rows_examined: 1,
          first_seen: null,
          last_seen: null
        }
      ]
    },
    slow_sql_events: {
      available: true,
      rows: [
        {
          occurred_at: "2026-08-27T11:59:00Z",
          duration_ms: 1200,
          controller: "Api::JobsController",
          action: "index",
          sql: "SELECT * FROM jobs",
          fingerprint: "select-from-jobs"
        }
      ]
    }
  }
}
