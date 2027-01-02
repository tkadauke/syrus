import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, renderHook, screen, waitFor, within } from "@testing-library/react"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import { patchJson } from "../../api/client"
import { ActionPreferences } from "../ActionPreferences"
import { currentShortcut, defaultShortcut, useActionPreferencesOwner, useActionShortcut } from "../preferences"
import { useRecentActions } from "../recent"
import { actionHarness, book, fixtureCommand, scope } from "../testing"
import type { Provider } from "../types"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), patchJson: vi.fn() }))

afterEach(() => {
  localStorage.clear()
  vi.resetAllMocks()
})

function setup(commands: Provider["commands"] = () => []) {
  const cache = new QueryClient()
  const signIn = (id: number) => cache.setQueryData(["bootstrap"], { current_user: { id, action_shortcut: defaultShortcut } })
  signIn(1)
  const open = vi.fn()
  function Shell() {
    useActionPreferencesOwner()
    useActionShortcut(open)
    return <ActionPreferences />
  }
  render(
    <QueryClientProvider client={cache}>
      <Shell />
    </QueryClientProvider>
  )
  vi.mocked(patchJson).mockImplementation(async (_, body) => body)
  const harness = actionHarness({ source: "browser", commands })
  onTestFinished(harness.dispose)
  return { ...harness, signIn, open, cache }
}

it("discovers global inventory 698–700, saves, toggles and clears only after confirmation", async () => {
  const { client, search } = setup()
  const rows = await search("Actions")
  const row = (id: number) => rows.find((item) => item.inventory.includes(id))!
  expect(row(698)).toMatchObject({ label: "Manage action shortcuts", target: "global", flow: "picker" })
  expect(row(699)).toMatchObject({ label: "Toggle action shortcuts", target: "global", flow: "direct" })
  expect(row(700)).toMatchObject({ label: "Clear recent actions", target: "global", flow: "confirmation" })
  expect(() => client.prepare(row(698), { character: "/", enabled: true })).toThrow(TypeError)
  const custom = { character: "!", enabled: true }
  await act(async () => {
    await client.prepare(row(698), custom)!.execute()
  })
  expect(currentShortcut(1)).toEqual(custom)
  const toggle = (await search("Toggle action shortcuts"))[0]
  await act(async () => {
    await client.prepare(toggle)!.execute()
  })
  expect(currentShortcut(1)).toEqual({ ...custom, enabled: false })
  const available = await search()
  const recent = renderHook(() => useRecentActions(1, available))
  const review = client.prepare(available.find((item) => item.inventory.includes(700))!)!
  await review.execute()
  expect(recent.result.current.map((item) => item.key)).toEqual(["toggle", "manage"])
  await act(async () => {
    await review.execute(true)
  })
  expect(recent.result.current).toEqual([])
})

it("rechecks plugin reservations for 698 and 699 while preserving the active shortcut", async () => {
  const { cache, client, search, open } = setup()
  const choice = { character: "a", enabled: true }
  const [manage] = await search("Manage action shortcuts")
  const pending = client.prepare(manage, choice)!
  function reservations(keys: string[], shortcut = defaultShortcut) {
    act(() => {
      cache.setQueryData(["bootstrap"], { current_user: { id: 1, action_shortcut: shortcut, action_reserved_keys: keys } })
    })
  }
  reservations(["a"])
  await expect(pending.execute()).rejects.toThrow()
  expect(currentShortcut(1)).toEqual(defaultShortcut)
  reservations(["a"], choice)
  expect(await screen.findByRole("alert")).toHaveTextContent("still opens Actions")
  fireEvent.keyDown(window, { key: "a" })
  expect(open).toHaveBeenCalledOnce()
  await act(async () => {
    await client.prepare((await search("Toggle action shortcuts"))[0])!.execute()
  })
  expect(currentShortcut(1)?.enabled).toBe(false)
  await waitFor(() => expect(screen.getByRole("checkbox")).toBeDisabled())
  expect((await search("Toggle action shortcuts"))[0].disabled).toBeTruthy()
  const [blocked] = await search("Manage action shortcuts")
  expect(() => client.prepare(blocked, choice)).toThrow(TypeError)
  reservations([], { ...choice, enabled: false })
  await act(async () => {
    await client.prepare((await search("Toggle action shortcuts"))[0])!.execute()
  })
  expect(currentShortcut(1)).toEqual(choice)
})

it("keeps the saved binding after a failed write and never promotes a handoff or failure", async () => {
  const { client, search, open } = setup(() => [{ ...fixtureCommand(), flow: "protected", handoff: async () => ({ status: "handoff" }) }])
  await client.prepare((await search("renew loan"))[0])!.execute()
  vi.mocked(patchJson).mockRejectedValueOnce(new Error())
  await expect(client.prepare((await search("Toggle action shortcuts"))[0])!.execute()).rejects.toThrow()
  fireEvent.keyDown(window, { key: ">" })
  expect(open).toHaveBeenCalledOnce()
  expect(localStorage.getItem("syrus.actions.recent.1")).toBeNull()
})

it("rejects prepared preferences when switching accounts and discards a late save", async () => {
  const { client, search, signIn, context } = setup()
  const [toggle] = await search("Toggle action shortcuts")
  const prepared = client.prepare(toggle)!
  act(() => {
    signIn(2)
  })
  expect(await prepared.execute()).toBeUndefined()
  expect(await search("Toggle action shortcuts")).toEqual([])
  act(() => {
    signIn(1)
  })
  const pending = client.prepare((await search("Toggle action shortcuts"))[0])!.execute()
  act(() => {
    signIn(2)
    context.update({ ...scope, account: 2 })
  })
  expect(await pending).toBeUndefined()
  expect(currentShortcut(2)).toEqual(defaultShortcut)
  expect(localStorage.getItem("syrus.actions.recent.1")).toBeNull()
  expect(localStorage.getItem("syrus.actions.recent.2")).toBeNull()
})

it("checks conflicts and matches the produced character outside editors, including Shift, until disabled or reset", async () => {
  const { open } = setup()
  const field = () => screen.getByRole("textbox", { name: "Custom character" })
  const save = screen.getByRole("button", { name: "Save shortcut" })
  fireEvent.change(field(), { target: { value: "G" } })
  expect(save).toBeDisabled()
  expect(screen.getByRole("alert")).toHaveTextContent("already used")
  fireEvent.change(field(), { target: { value: ":" } })
  fireEvent.click(save)
  await waitFor(() => expect(currentShortcut(1)?.character).toBe(":"))
  await waitFor(() => expect(screen.getByRole("checkbox")).toBeEnabled())
  fireEvent.keyDown(field(), { key: ":" })
  for (const event of [{ key: ">" }, { key: ":", ctrlKey: true }, { key: ":", repeat: true }, { key: ":", isComposing: true }]) fireEvent.keyDown(window, event)
  expect(open).not.toHaveBeenCalled()
  fireEvent.keyDown(window, { key: ":", shiftKey: true, code: "Period" })
  expect(open).toHaveBeenCalledOnce()
  fireEvent.click(screen.getByRole("button", { name: "Disabled" }))
  await waitFor(() => expect(screen.getByRole("checkbox")).not.toBeChecked())
  fireEvent.keyDown(window, { key: ":" })
  expect(open).toHaveBeenCalledOnce()
  fireEvent.click(screen.getByRole("checkbox"))
  await waitFor(() => expect(screen.getByRole("checkbox")).toBeChecked())
  expect(field()).toHaveValue(":")
  fireEvent.click(screen.getByRole("button", { name: "Reset to >" }))
  await waitFor(() => expect(field()).toHaveValue(">"))
  await waitFor(() => expect(screen.getByRole("button", { name: ">" })).toHaveAttribute("aria-pressed", "true"))
  fireEvent.keyDown(window, { key: ">", shiftKey: true })
  expect(open).toHaveBeenCalledTimes(2)
})

it("keeps only eight unique completed IDs, filtered against current permissions and plugin availability", async () => {
  let allowed = true
  const { client, search, context } = setup(() => [
    ...Array.from({ length: 10 }, (_, i) => fixtureCommand({ key: "book" + i, eligible: () => allowed || (i === 9 ? "Blocked" : false) })),
    fixtureCommand({ key: "cancel", prepare: () => async () => ({ status: "cancelled" }) }),
    fixtureCommand({
      key: "fail",
      prepare: () => async () => {
        throw new Error()
      }
    })
  ])
  async function run(key: string) {
    const row = (await search("renew loan")).find((r) => r.key === key)!
    return client.prepare(row, { query: "private" })!.execute(true)
  }
  for (let i = 0; i < 10; i++) await run("book" + i)
  await run("book5")
  await run("cancel")
  await expect(run("fail")).rejects.toThrow()
  const expected = [5, 9, 8, 7, 6, 4, 3, 2].map((i) => "action_library.loans.book" + i)
  expect(JSON.parse(localStorage.getItem("syrus.actions.recent.1")!)).toEqual(expected)
  const recent = renderHook(({ account, rows }) => useRecentActions(account, rows), { initialProps: { account: 1, rows: await search() } })
  expect(recent.result.current.map((item) => item.id)).toEqual(expected)
  recent.rerender({ account: 2, rows: await search() })
  expect(recent.result.current).toEqual([])
  allowed = false
  recent.rerender({ account: 1, rows: await search() })
  expect(recent.result.current).toEqual([])
  allowed = true
  context.update({ ...scope, plugins: [] })
  recent.rerender({ account: 1, rows: await search() })
  expect(recent.result.current).toEqual([])
  context.update(scope)
  context.publish({ current: book })
  recent.rerender({ account: 1, rows: await search() })
  const clear = () => screen.getByRole("button", { name: "Clear recent actions" })
  fireEvent.click(clear())
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Cancel" }))
  expect(recent.result.current.map((item) => item.id)).toEqual(expected)
  fireEvent.click(clear())
  fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Clear recent actions" }))
  await waitFor(() => expect(recent.result.current).toEqual([]))
})
