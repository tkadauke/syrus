import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"

import { retentionFields } from "./appChromeV2/adminSearchFields"
import { RetentionSettings } from "./RetentionSettings"

function retentionPayload(overrides: Record<string, unknown> = {}) {
  return {
    tables: [
      {
        key: "notification",
        table_name: "notifications",
        description: "In-app user notifications.",
        category: "Product",
        setting_key: "notification_retention_days",
        unit: "days",
        default_value: 30,
        retention_value: 30,
        row_count_estimate: 1000,
        byte_size_estimate: 204800,
        estimated_max_byte_size: 204800,
        computed_at: "2026-09-16T00:00:00Z",
        archivable: false,
        archive_setting_key: null,
        archive_before_delete: false
      }
    ],
    available_space: {
      available_bytes: 10 * 1024 ** 3,
      source: "measured",
      computed_at: "2026-09-16T00:00:00Z"
    },
    retention_available_space_override_gb: 0,
    storage_limits: {
      prepared_layer_cache_default_bytes: 10 * 1024 ** 3,
      coding_workspace_bytes: 10 * 1024 ** 3,
      prepared_layer_cache_workers: [
        {
          hostname: "worker-a",
          worker_storage_key: "storage-a",
          budget_bytes: 3 * 1024 ** 3,
          source: "worker_environment",
          observed_at: "2026-09-16T00:00:00Z"
        }
      ]
    },
    coworker_environment_recovery: {
      rollback_retention_count: 2,
      launch_failure_threshold: 3
    },
    ...overrides
  }
}

function archivableTable(overrides: Record<string, unknown> = {}) {
  return {
    key: "run_diagnostic",
    table_name: "run_diagnostics",
    description: "Per-failed-Run diagnostic snapshots.",
    category: "Diagnostics",
    setting_key: "run_diagnostic_retention_days",
    unit: "days",
    default_value: 30,
    retention_value: 30,
    row_count_estimate: 500,
    byte_size_estimate: 102400,
    estimated_max_byte_size: 102400,
    computed_at: "2026-09-16T00:00:00Z",
    archivable: true,
    archive_setting_key: "run_diagnostic_archive_before_delete",
    archive_before_delete: false,
    ...overrides
  }
}

function retentionArchivesPayload(overrides: Record<string, unknown> = {}) {
  return {
    retention_key: "run_diagnostic",
    archives: [],
    pagination: { page: 1, per_page: 20, total: 0, total_pages: 0, first_item: 0, last_item: 0 },
    ...overrides
  }
}

function retentionForm(label: string) {
  return screen.getByLabelText<HTMLInputElement>(label).form!
}

function renderRoute(fragment = "") {
  if (!vi.isMockFunction(window.fetch)) {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(retentionPayload())))
  }
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/admin/retention_settings" + fragment]}>
        <RetentionSettings />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("RetentionSettings", () => {
  afterEach(() => vi.restoreAllMocks())

  it.each([
    ["retention-value-run_diagnostic", "Retention window for run_diagnostics"],
    ["retention-infinite-run_diagnostic", "Infinite retention"],
    ["retention-archive-run_diagnostic", "Archive before delete"]
  ])("resolves #%s in the correct loaded table without editing it", async (id, label) => {
    const tables = [...retentionPayload().tables, archivableTable()]
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(retentionPayload({ tables })))
    renderRoute("#" + id)
    await screen.findByText("run_diagnostics")
    const form = retentionForm("Retention window for run_diagnostics")
    const control = within(form).getByLabelText(label)
    await waitFor(() => expect(control.parentElement).toHaveFocus())
    expect(within(form).getByRole("spinbutton")).toHaveValue(30)
    for (const checkbox of within(form).getAllByRole("checkbox")) expect(checkbox).not.toBeChecked()
    const ids = retentionFields((key) => key, tables).map((field) => field.id)
    const inputs = Array.from(screen.getByRole("main").querySelectorAll("input"), (input) => input.id)
    expect(ids.sort()).toEqual(inputs.sort())
    expect(new Set(ids).size).toBe(ids.length)
  })

  it("renders a row per table with current and estimated size", async () => {
    renderRoute()

    expect(await screen.findByText("notifications")).toBeInTheDocument()
    expect(screen.getByText("In-app user notifications.")).toBeInTheDocument()
    expect(screen.getByText("1,000 rows (200KB)")).toBeInTheDocument()
    expect(screen.getByText("Prepared workspace cache default")).toBeInTheDocument()
    expect(screen.getAllByText("10GB").length).toBeGreaterThanOrEqual(2)
    expect(screen.getByText(/worker-a: 3GB/)).toBeInTheDocument()
    expect(screen.getByText(/worker environment override/)).toBeInTheDocument()
  })

  it("sets a table to infinite retention and saves 0", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/admin/retention_settings" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            retentionPayload({
              message: "Retention settings updated.",
              tables: [{ ...retentionPayload().tables[0], retention_value: 0, estimated_max_byte_size: null }]
            })
          )
        )
      }
      return Promise.resolve(jsonResponse(retentionPayload()))
    })

    renderRoute()
    await screen.findByText("notifications")

    fireEvent.click(screen.getByLabelText("Infinite retention"))
    fireEvent.click(within(retentionForm("Infinite retention")).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/admin/retention_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ retention_settings: { notification_retention_days: 0, notification_retention_days_infinite: true } })
        })
      )
    })
    expect(await screen.findByText("Unbounded")).toBeInTheDocument()
  })

  it("sets a previously-infinite table back to a finite value", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/admin/retention_settings" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            retentionPayload({
              message: "Retention settings updated.",
              tables: [{ ...retentionPayload().tables[0], retention_value: 45, estimated_max_byte_size: 300000 }]
            })
          )
        )
      }
      return Promise.resolve(
        jsonResponse(
          retentionPayload({
            tables: [{ ...retentionPayload().tables[0], retention_value: 0, estimated_max_byte_size: null }]
          })
        )
      )
    })

    renderRoute()
    await screen.findByText("notifications")

    const infiniteCheckbox = screen.getByLabelText("Infinite retention") as HTMLInputElement
    expect(infiniteCheckbox.checked).toBe(true)

    fireEvent.click(infiniteCheckbox)
    const numberInput = screen.getByDisplayValue("30")
    fireEvent.change(numberInput, { target: { value: "45" } })
    fireEvent.click(within(retentionForm("Infinite retention")).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/admin/retention_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ retention_settings: { notification_retention_days: 45, notification_retention_days_infinite: false } })
        })
      )
    })
  })

  it("blocks a blank finite retention value before it can be saved as infinite", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(retentionPayload())))

    renderRoute()
    await screen.findByText("notifications")

    const numberInput = screen.getByLabelText<HTMLInputElement>("Retention window for notifications")
    fireEvent.change(numberInput, { target: { value: "" } })
    fireEvent.submit(numberInput.form!)

    expect(await screen.findByRole("alert")).toHaveTextContent("Enter a retention window of at least 1.")
    expect(fetchSpy).not.toHaveBeenCalledWith(
      "/api/v1/app/admin/retention_settings",
      expect.objectContaining({
        method: "PATCH"
      })
    )
  })

  it("does not save a blank finite retention value as infinite", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(retentionPayload()))

    renderRoute()
    await screen.findByText("notifications")

    const input = screen.getByLabelText<HTMLInputElement>("Retention window for notifications")
    fireEvent.change(input, { target: { value: "" } })

    expect(within(input.form!).getByRole("button", { name: "Save" })).toBeDisabled()
    fireEvent.submit(input.form!)
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/admin/retention_settings", expect.objectContaining({ method: "PATCH" }))
  })

  it("saves the manual available-space override", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input) === "/api/v1/app/admin/retention_settings" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            retentionPayload({
              message: "Retention settings updated.",
              retention_available_space_override_gb: 500,
              available_space: { available_bytes: 500 * 1024 ** 3, source: "manual", computed_at: "2026-09-16T00:00:00Z" }
            })
          )
        )
      }
      return Promise.resolve(jsonResponse(retentionPayload()))
    })

    renderRoute()
    await screen.findByText("notifications")

    const overrideInput = screen.getByLabelText("Manual available space override (GB)")
    fireEvent.change(overrideInput, { target: { value: "500" } })
    fireEvent.click(within(overrideInput.closest("section")!).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/admin/retention_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({ retention_settings: { retention_available_space_override_gb: 500 } })
        })
      )
    })
  })

  it("toggles archive-before-delete for an archivable table and shows the resulting archive with a working download link", async () => {
    const table = archivableTable()
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/admin/retention_settings" && init?.method === "PATCH") {
        return Promise.resolve(
          jsonResponse(
            retentionPayload({
              message: "Retention settings updated.",
              tables: [{ ...table, archive_before_delete: true }]
            })
          )
        )
      }
      if (url.startsWith("/api/v1/app/admin/retention_archives")) {
        return Promise.resolve(
          jsonResponse(
            retentionArchivesPayload({
              archives: [
                {
                  id: 1,
                  pruned_before: "2026-08-01T00:00:00Z",
                  row_count: 42,
                  byte_size: 2048,
                  created_at: "2026-08-02T00:00:00Z",
                  filename: "run_diagnostic-20260802000000.jsonl.gz",
                  download_path: "/api/v1/app/admin/retention_archives/1/download"
                }
              ],
              pagination: { page: 1, per_page: 20, total: 1, total_pages: 1, first_item: 1, last_item: 1 }
            })
          )
        )
      }
      return Promise.resolve(jsonResponse(retentionPayload({ tables: [table] })))
    })

    renderRoute()
    await screen.findByText("run_diagnostics")

    fireEvent.click(screen.getByLabelText("Archive before delete"))
    fireEvent.click(within(retentionForm("Archive before delete")).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/admin/retention_settings",
        expect.objectContaining({
          method: "PATCH",
          body: JSON.stringify({
            retention_settings: {
              run_diagnostic_retention_days: 30,
              run_diagnostic_retention_days_infinite: false,
              run_diagnostic_archive_before_delete: true
            }
          })
        })
      )
    })

    fireEvent.click(screen.getByRole("button", { name: "View archives" }))

    const downloadLink = await screen.findByRole("link", { name: "Download" })
    expect(downloadLink).toHaveAttribute("href", "/api/v1/app/admin/retention_archives/1/download")
  })

  it("does not show a view-archives toggle for a non-archivable table", async () => {
    renderRoute()

    await screen.findByText("notifications")

    expect(screen.queryByRole("button", { name: "View archives" })).not.toBeInTheDocument()
    expect(screen.queryByLabelText("Archive before delete")).not.toBeInTheDocument()
  })
})
