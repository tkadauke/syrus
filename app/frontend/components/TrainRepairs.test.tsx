import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import type { MergeTrainStatus } from "../api/epics"
import { TrainRepairs } from "./TrainRepairs"

afterEach(() => vi.restoreAllMocks())

function renderActions() {
  const status = {
    id: 18,
    repairs: [
      { operation: "rebuild_train", job_id: 4 },
      { operation: "eject_member", job_id: 7 }
    ]
  } as MergeTrainStatus
  render(
    <QueryClientProvider client={new QueryClient()}>
      <TrainRepairs status={status} />
    </QueryClientProvider>
  )
}

describe("TrainRepairs", () => {
  it("checks the named conflict before confirming and uses the same train on execution", async () => {
    const repairs: Record<string, unknown>[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      if (String(input) === "/api/v1/app/jobs/7/repair" && init?.method === "POST") repairs.push(JSON.parse(String(init.body)))
      return jsonResponse({})
    })
    renderActions()
    const name = "Eject JOB-7 and rebuild"
    fireEvent.click(screen.getByRole("button", { name }))
    const dialog = await screen.findByRole("dialog")
    expect(repairs).toMatchObject([{ operation: "eject_member", train_id: 18, preview: true }])
    fireEvent.click(within(dialog).getByRole("button", { name }))
    await waitFor(() => expect(repairs[1]).toMatchObject({ operation: "eject_member", train_id: 18 }))
    expect(repairs[1].preview).toBeUndefined()
  })

  it("shows a failed preflight without opening a confirmation", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ error: { code: "conflict", message: "Head changed" } }, 409))
    renderActions()
    fireEvent.click(screen.getByRole("button", { name: "Rebuild train" }))
    expect(await screen.findByRole("alert")).toHaveTextContent("Head changed")
    expect(screen.queryByRole("dialog")).toBeNull()
  })
})
