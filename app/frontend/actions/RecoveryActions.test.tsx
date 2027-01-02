import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, vi } from "vitest"
import { postJson } from "../api/client"
import { ActionScope, useActionPublisher } from "./ActionScope"
import { RecoveryActions } from "./RecoveryActions"

vi.mock("../api/client", async (original) => ({ ...(await original<typeof import("../api/client")>()), postJson: vi.fn() }))

function setup(admin = true) {
  const bootstrap = { current_user: { id: 1, role: "user", admin, locale: "en" as const }, app: {} }
  const cache = new QueryClient()
  cache.setQueryData(["bootstrap"], bootstrap)
  const target = { type: "job", id: "17", revision: "8" }
  function Job() {
    useActionPublisher({ current: target })
    return <RecoveryActions />
  }
  vi.mocked(postJson)
    .mockReset()
    .mockImplementation(async (path, body) => {
      if (path.endsWith("/discover"))
        return {
          rows:
            (body as { provider: string }).provider === "core.recovery"
              ? [{ key: "reenqueue_work" }, { key: "repair_queue_affinity", disabled: "No replacement" }, { key: "wake_provider_admission" }]
              : []
        }
      if (path.endsWith("/lookup")) return { rows: [{ type: "user", id: "32", revision: "1", label: "USER-32 · Ada" }] }
      if (path.endsWith("/preview")) return { details: { workflow_id: 51 }, token: "preview" }
      throw new Error("Unexpected submission")
    })
  render(
    <QueryClientProvider client={cache}>
      <MemoryRouter>
        <ActionScope bootstrap={bootstrap}>
          <Job />
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return target
}

it("discovers real recovery commands, reviews a waiting Workflow, edits and cancels", async () => {
  const target = setup()
  fireEvent.click(await screen.findByRole("button", { name: "Recovery" }))
  expect(await screen.findByRole("button", { name: /No replacement/ })).toBeDisabled()
  fireEvent.click(screen.getByRole("button", { name: "Re-enqueue work" }))
  fireEvent.change(await screen.findByLabelText("Work to re-enqueue"), { target: { value: "workflow_id" } })
  fireEvent.change(screen.getByLabelText("Workflow ID awaiting its first Run"), { target: { value: "51" } })
  fireEvent.change(screen.getByLabelText("Audit reason"), { target: { value: "Interrupted scheduling" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  expect(await screen.findByText("51")).toBeTruthy()
  expect(vi.mocked(postJson).mock.calls.find(([path]) => path.endsWith("/preview"))?.[1]).toMatchObject({
    target,
    fields: { workflow_id: "51", reason: "Interrupted scheduling" }
  })
  fireEvent.click(screen.getByRole("button", { name: "Edit" }))
  expect(screen.getByLabelText("Workflow ID awaiting its first Run")).toHaveValue("51")
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(vi.mocked(postJson).mock.calls.some(([path]) => path.endsWith("/submit"))).toBe(false)
})

it("opens the provider form only after the operator chooses the explicit user", async () => {
  setup()
  fireEvent.click(await screen.findByRole("button", { name: "Recovery" }))
  fireEvent.click(await screen.findByRole("button", { name: "Wake provider admission" }))
  fireEvent.change(screen.getByLabelText("Target ID"), { target: { value: "32" } })
  fireEvent.click(screen.getByRole("button", { name: "Find target" }))
  fireEvent.click(await screen.findByRole("button", { name: "USER-32 · Ada" }))
  expect(await screen.findByText("USER-32")).toBeTruthy()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
})

it("hides the recovery launcher from non-admins", () => {
  setup(false)
  expect(screen.queryByRole("button", { name: "Recovery" })).toBeNull()
})

it("lets the operator retry failed discovery without closing Recovery", async () => {
  setup()
  vi.mocked(postJson).mockResolvedValueOnce({ rows: [], failed: true })
  fireEvent.click(await screen.findByRole("button", { name: "Recovery" }))
  fireEvent.click(await screen.findByRole("button", { name: "Retry" }))
  expect(await screen.findByRole("button", { name: "Re-enqueue work" })).toBeEnabled()
  expect(screen.queryByRole("alert")).toBeNull()
})

it("keeps successful empty discovery distinct from a failed request", async () => {
  setup()
  vi.mocked(postJson).mockResolvedValueOnce({ rows: [] })
  fireEvent.click(await screen.findByRole("button", { name: "Recovery" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("No recovery commands")
  expect(screen.queryByRole("button", { name: "Retry" })).toBeNull()
})
