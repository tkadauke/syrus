import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import AdminRules from "./AdminRules"

afterEach(() => vi.restoreAllMocks())

it("shows suspended recovery and requires an explicit rewind checkpoint before activation", async () => {
  const rule = {
    id: 4,
    name: "Owners",
    state: "invalid",
    recovery: "Restore the credential.",
    active_version_id: 7,
    versions: [
      { id: 7, number: 1, incremental: true },
      { id: 8, number: 2, incremental: true }
    ]
  }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ rules: [rule] }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        <AdminRules />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText(rule.recovery)).toBeInTheDocument()
  expect(screen.getByText("Observation suspended")).toBeInTheDocument()
  const button = screen.getByRole("button", { name: "Test and activate" })
  expect(button).toBeDisabled()
  fireEvent.change(screen.getByRole("combobox", { name: /Cursor/ }), { target: { value: "rewind" } })
  expect(button).toBeDisabled()
  fireEvent.change(screen.getByRole("spinbutton"), { target: { value: "12" } })
  fireEvent.click(button)
  await waitFor(() =>
    expect(fetch).toHaveBeenCalledWith(
      "/api/v1/app/admin/data_invariants/rules/4/activate",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ version_id: 8, operation: "rewind", from_check_id: "12" }) })
    )
  )
})
