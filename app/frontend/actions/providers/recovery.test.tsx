import { act, fireEvent, screen } from "@testing-library/react"
import { expect, it, onTestFinished, vi } from "vitest"
import { postJson } from "../../api/client"
import { actionHarness, scope } from "../testing"
import recovery from "./recovery"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn() }))

const job = { type: "job", id: "17", revision: "8" }
function setup() {
  const harness = actionHarness(recovery)
  onTestFinished(harness.dispose)
  harness.context.publish({ current: job })
  const commands = recovery.commands(harness.context.snapshot())
  vi.mocked(postJson)
    .mockReset()
    .mockImplementation(async (path, body) => {
      if (path.endsWith("/discover"))
        return { rows: (body as { provider: string }).provider === "action_library.loans" ? commands.map(({ key }) => ({ key })) : [] }
      if (path.endsWith("/preview")) return { details: { train_id: 25, heads: { "17": "reviewed-head" } }, token: "bound" }
      if (path.endsWith("/lookup")) return { rows: [{ ...job, label: "Selected job" }] }
      throw new Error("unexpected submit")
    })
  return harness
}

it("covers the core recovery inventory with protected workflows", async () => {
  const rows = await setup().search("Recovery")
  expect(rows.flatMap((row) => row.inventory).sort((a, b) => a - b)).toEqual([
    686, 687, 688, 689, 690, 691, 692, 693, 694, 695, 696, 733, 734, 735, 736, 737, 738, 739, 740, 741, 742
  ])
  expect(rows.every((row) => row.flow === "protected")).toBe(true)
})

it("reviews the exact train and cancels before creating a pending action", async () => {
  const { client, search } = setup()
  const [row] = await search("Rebuild merge train")
  const prepared = client.prepare(row)!
  expect(prepared.targets).toEqual([job])
  let pending: ReturnType<typeof prepared.execute>
  act(() => {
    pending = prepared.execute()
  })
  fireEvent.change(await screen.findByLabelText("Merge train ID"), { target: { value: "25" } })
  fireEvent.change(await screen.findByLabelText("Audit reason"), { target: { value: "Interrupted build" } })
  fireEvent.click(screen.getByRole("button", { name: "Review" }))
  expect(await screen.findByText(/reviewed-head/)).toBeTruthy()
  expect(screen.getByRole("button", { name: "Continue to confirmation" })).toBeTruthy()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(await pending!).toMatchObject({ status: "cancelled" })
  expect(vi.mocked(postJson).mock.calls.some(([url]) => url.endsWith("/submit"))).toBe(false)
})

it("requires a real explicit choice away from a Job and retires it on navigation", async () => {
  const { client, search, context, signal } = setup()
  context.update({ ...scope, route: "/admin" })
  const [row] = await search("Eject train member")
  expect(client.prepare(row)).toBeUndefined()
  const [choice] = await client.lookup(row, "17", signal)
  const prepared = client.prepare(row, undefined, choice)!
  context.publish({ current: { ...job, revision: "9" } })
  expect(await prepared.execute()).toBeUndefined()
  expect(screen.queryByRole("dialog")).toBeNull()
})
