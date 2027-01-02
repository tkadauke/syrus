import { screen, fireEvent } from "@testing-library/react"
import { expect, it, vi, onTestFinished } from "vitest"
import { actionHarness, scope } from "@app/actions/testing"
import { jsonResponse } from "@app/testSupport"
import provider from "./notes"

const keys = ["acknowledge", "discuss", "reply"]
function setup() {
  const harness = actionHarness(provider)
  onTestFinished(harness.dispose)
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (path) => {
    if (String(path).endsWith("/discover")) return jsonResponse({ rows: keys.map((key) => ({ key, disabled: null })), failed: false })
    if (String(path).endsWith("/lookup")) return jsonResponse({ rows: [{ id: "3:8", type: "review_note", revision: "7", label: "Target" }], failed: false })
    if (String(path).endsWith("/review_notes/8"))
      return jsonResponse({
        note: { id: 8, job_id: 3, path: "example.rb", title: "A note", state: "open", side: "new", start_line: 5, end_line: 9, diff_review_version_id: 11 }
      })
    if (String(path).endsWith("/start_discussion")) return jsonResponse({ redirect_to: "/chats/4" })
    return jsonResponse({ message: "Saved", started: true, status: "created" })
  })
  return { ...harness, fetch }
}

it("exposes the owned inventory through the shared client and retires choices on disablement", async () => {
  const { search, client, signal, context } = setup()
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual([409, 410, 411])
  const row = rows.find((row) => row.target === "explicit")!
  const [choice] = await client.lookup(row, "", signal)
  expect(client.prepare(row)).toBeUndefined()
  const prepared = client.prepare(row, undefined, choice)!
  context.update({ ...scope, plugins: [] })
  expect(await prepared.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
})

it("rechecks the selected record before applying an action", async () => {
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.key === "acknowledge")!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  fetch.mockResolvedValueOnce(jsonResponse({ rows: [], failed: false }))
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.every(([path]) => String(path).includes("/actions/"))).toBe(true)
})

it.each([[409, "POST", "/api/v1/app/jobs/3/review_notes/8/acknowledge"]] as const)("executes %i on the chosen target", async (id, method, path) => {
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.inventory.includes(id))!
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  if (prepared.confirmation) expect(await prepared.execute()).toBeUndefined()
  expect(await prepared.execute(true)).toMatchObject({ status: "completed" })
  const [url, init] = fetch.mock.calls.at(-1)!
  expect(String(url).split("?")[0]).toBe(path)
  expect(init?.method).toBe(method)
})

it.each([410, 411])("collects input for %i and preserves the review note anchor", async (id) => {
  const assign = vi.fn()
  vi.stubGlobal("location", { ...window.location, assign })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.inventory.includes(id))!
  const [choice] = await client.lookup(row, "", signal)
  const result = client.prepare(row, undefined, choice)!.execute()
  const prompt = await screen.findByRole("textbox")
  fireEvent.change(prompt, { target: { value: "Check this range" } })
  fireEvent.submit(prompt.closest("form")!)
  await result
  const [path, init] = fetch.mock.calls.at(-1)!
  const body = JSON.parse(String(init?.body))
  if (id === 410) {
    expect(path).toBe("/api/v1/app/jobs/3/review_notes/8/start_discussion")
    expect(body.message).toEqual("Check this range")
    expect(assign).toHaveBeenCalledWith("/chats/4")
  } else {
    expect(path).toBe("/api/v1/app/jobs/3/diff_review_comments")
    expect(body.diff_review_comment).toMatchObject({ path: "example.rb", new_line: 9, body: "Check this range", context: { review_note_id: 8 } })
  }
})

it("discards a cancelled reply without posting a draft", async () => {
  const { search, client, signal, fetch } = setup()
  const row = (await search()).find((row) => row.inventory.includes(411))!
  const [choice] = await client.lookup(row, "", signal)
  const result = client.prepare(row, undefined, choice)!.execute()
  fireEvent.click(await screen.findByRole("button", { name: "Cancel" }))
  expect(await result).toMatchObject({ status: "cancelled" })
  expect(fetch.mock.calls.some(([path]) => String(path).endsWith("/diff_review_comments"))).toBe(false)
})
