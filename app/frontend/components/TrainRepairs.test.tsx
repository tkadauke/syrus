import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { describe, expect, it, vi } from "vitest"
import { postJson } from "../api/client"
import type { MergeTrainStatus } from "../api/epics"
import { TrainRepairs } from "./TrainRepairs"

vi.mock("../api/client", () => ({ postJson: vi.fn() }))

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
    vi.mocked(postJson).mockReset().mockResolvedValue({})
    renderActions()
    const name = "Eject JOB-7 and rebuild"
    fireEvent.click(screen.getByRole("button", { name }))
    const dialog = await screen.findByRole("dialog")
    expect(postJson).toHaveBeenCalledTimes(1)
    expect(postJson).toHaveBeenCalledWith("/api/v1/app/jobs/7/repair", { operation: "eject_member", train_id: 18, preview: true })
    fireEvent.click(within(dialog).getByRole("button", { name }))
    await waitFor(() => expect(postJson).toHaveBeenLastCalledWith("/api/v1/app/jobs/7/repair", { operation: "eject_member", train_id: 18 }))
  })

  it("shows a failed preflight without opening a confirmation", async () => {
    vi.mocked(postJson).mockReset().mockRejectedValue(new Error("Head changed"))
    renderActions()
    fireEvent.click(screen.getByRole("button", { name: "Rebuild train" }))
    expect(await screen.findByRole("alert")).toHaveTextContent("Head changed")
    expect(screen.queryByRole("dialog")).toBeNull()
  })
})
