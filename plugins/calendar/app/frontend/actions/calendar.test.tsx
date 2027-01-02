import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { ActionClient } from "@app/actions/client"
import { registerActions } from "@app/actions/providers"
import { scope } from "@app/actions/testing"
import CalendarRoute from "../routes/Calendar"
import calendar from "./calendar"

afterEach(() => vi.restoreAllMocks())

function setup() {
  const reads: URLSearchParams[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    const params = new URL(String(url), "https://example.org").searchParams
    reads.push(params)
    return jsonResponse({
      events: ["One", "Two"].map((source_id) => ({
        source_id,
        id: source_id,
        kind: "task",
        title: source_id,
        starts_at: params.get("starts_at"),
        state: "planned",
        metadata: {},
        destination_path: "/"
      })),
      failures: []
    })
  })
  const dispose = registerActions("action_library", "calendar", { default: calendar })
  let client: ActionClient
  function Owner() {
    const store = useActionContext()!
    client = new ActionClient(store)
    return <CalendarRoute />
  }
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/calendar"]}>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: [...scope.plugins] } }}>
          <Owner />
        </ActionScope>
      </MemoryRouter>
    </QueryClientProvider>
  )
  onTestFinished(() => {
    client.dispose()
    dispose?.()
  })
  async function run(id: number) {
    const rows = await client.search("", new AbortController().signal, { include: (id) => id === "action_library.calendar" })
    expect(rows.flatMap((row) => row.inventory)).toEqual([549, 550, 551, 552])
    await act(async () => {
      await client.prepare(rows.find((row) => row.inventory.includes(id))!)!.execute()
    })
  }
  return { run, reads }
}

it("cancels without navigating, validates an inclusive local range, and returns to today", async () => {
  const { run, reads } = setup()
  await screen.findByText("One")
  const original = reads.at(-1)!.toString()
  await run(550)
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(reads.at(-1)!.toString()).toBe(original)
  await run(551)
  const dialog = within(screen.getByRole("dialog"))
  fireEvent.change(dialog.getByLabelText("Start date"), { target: { value: "2031-03-09" } })
  fireEvent.change(dialog.getByLabelText("End date"), { target: { value: "2031-05-12" } })
  fireEvent.click(dialog.getByRole("button", { name: "Apply" }))
  expect(dialog.getByText(/42 days/)).toBeInTheDocument()
  fireEvent.change(dialog.getByLabelText("End date"), { target: { value: "2031-03-10" } })
  fireEvent.click(dialog.getByRole("button", { name: "Apply" }))
  await waitFor(() => expect(reads.at(-1)!.get("ends_at")).toBe(new Date(2031, 2, 11).toISOString()))
  expect(reads.at(-1)!.get("starts_at")).toBe(new Date(2031, 2, 9).toISOString())
  await run(549)
  await waitFor(() => expect(reads.at(-1)!.toString()).toBe(original))
})

it("chooses a date and applies the source through the existing filter tree", async () => {
  const { run, reads } = setup()
  await screen.findByText("One")
  await run(550)
  const dialog = within(screen.getByRole("dialog"))
  fireEvent.change(dialog.getByLabelText("Choose date"), { target: { value: "2030-01-02" } })
  fireEvent.click(dialog.getByRole("button", { name: "Apply" }))
  await waitFor(() => expect(reads.at(-1)!.get("starts_at")).toBe(new Date(2029, 11, 31).toISOString()))
  await screen.findByText("Two")
  await run(552)
  fireEvent.change(screen.getByRole("combobox", { name: "Event source" }), { target: { value: "One" } })
  fireEvent.click(screen.getByRole("button", { name: "Apply" }))
  expect(screen.queryByText("Two")).toBeNull()
  expect(screen.getByRole("button", { name: "One" })).toBeInTheDocument()
})
