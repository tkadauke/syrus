import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import AdminLocalBackups from "./AdminLocalBackups"

describe("AdminLocalBackups", () => {
  afterEach(() => vi.restoreAllMocks())

  it.each(["delete", "download"])("opens only the chosen backup for %s and leaves the decision to the administrator", async (operation) => {
    const backup = { uuid: "chosen", revision: "r1", completed_at: "2026-11-19T00:00:00Z", blob_count: 1, stored_bytes: 10 }
    const fetch = vi
      .spyOn(window, "fetch")
      .mockResolvedValue(jsonResponse({ root: { configured: true }, scan: { invalid: [] }, backups: [backup, { ...backup, uuid: "other" }] }))
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(false)
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MemoryRouter initialEntries={["/admin/local_backups?operation=" + operation + "&backup=chosen&revision=r1&account=1"]}>
          <AdminLocalBackups />
        </MemoryRouter>
      </QueryClientProvider>
    )
    expect(await screen.findByText("chosen")).toBeVisible()
    const download = screen.getByRole("link", { name: "Download" })
    expect(download).toHaveAttribute("href", "/api/v1/app/admin/local_backups/chosen/download?account=1&revision=r1")
    const remove = screen.getByRole("button", { name: "Delete" })
    expect(operation === "delete" ? remove : download).toHaveFocus()
    expect(confirm).not.toHaveBeenCalled()
    fireEvent.click(remove)
    expect(confirm).toHaveBeenCalled()
    expect(fetch.mock.calls.some(([, init]) => init?.method === "DELETE")).toBe(false)
  })

  it("renders sealed inventory controls", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        root: { configured: true, path: "/srv/backups" },
        scan: { discovered: 1, invalid: [] },
        backups: [
          {
            uuid: "backup-1",
            reason: "manual",
            database_adapter: "sqlite3",
            logical_bytes: 20,
            stored_bytes: 10,
            blob_count: 2,
            completed_at: "2026-11-19T00:00:00Z",
            validated_at: null,
            verification_state: "valid",
            source_application_version: "1.2.3",
            artifact_checksum: "abc",
            checksum_algorithm: "sha256",
            encryption_key_fingerprint: "sha256:def",
            pinned: false,
            state: "completed"
          }
        ]
      })
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <AdminLocalBackups />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("/srv/backups")).toBeInTheDocument()
    expect(screen.getByText("sqlite3")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Create backup" })).toBeInTheDocument()
    expect(screen.getByText(/final restore execution requires a separate explicit confirmation/i)).toBeInTheDocument()
    expect(screen.getByText(/bin\/disaster-recovery/)).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Validate" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Pin" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Download" })).toHaveAttribute("href", "/api/v1/app/admin/local_backups/backup-1/download")
  })
})
