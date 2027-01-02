import { beforeEach, expect, it, vi, onTestFinished } from "vitest"
import { postJson } from "../api/client"
import { registerActions } from "./providers"
import { actionHarness, book, fixtureCommand, scope } from "./testing"
import { adapter, type Choice, type Provider } from "./types"

// Exercise only the registered fixtures, independent of installed core catalogs.
vi.mock("./providers", async (original) => {
  const actual = await original<typeof import("./providers")>()
  return { ...actual, providers: (enabled: readonly string[]) => actual.providers(enabled).filter(({ id }) => !id.startsWith("core.")) }
})

vi.mock("../api/client", async (original) => ({ ...(await original<typeof import("../api/client")>()), postJson: vi.fn() }))

beforeEach(() => {
  vi.mocked(postJson).mockReset()
})

function setup(options: Partial<Provider> = {}, hooks = {}) {
  const harness = actionHarness({ source: "browser", commands: () => [fixtureCommand()], ...options }, hooks)
  onTestFinished(harness.dispose)
  return harness
}

it("matches aliases and consumes a reviewed operation once, including concurrent submissions", async () => {
  const hooks = { result: vi.fn(), invalidate: vi.fn() }
  const { client, search } = setup({}, hooks)
  const [row] = await search("library extend")
  expect(row.id).toBe("action_library.loans.renew")
  const review = client.prepare(row)!
  expect(review.targets).toEqual([book])
  expect(await review.execute()).toBeUndefined()
  const first = review.execute(true)
  expect(await review.execute(true)).toBeUndefined()
  expect(await first).toMatchObject({ status: "completed" })
  expect(await review.execute(true)).toBeUndefined()
  expect(hooks.invalidate).toHaveBeenCalledWith(["loans"])
  expect(hooks.result).toHaveBeenCalledTimes(1)
  expect(postJson).not.toHaveBeenCalled()
})

it("restores nested publishers and never narrows a changed bulk selection", async () => {
  const { client, search, context } = setup({ commands: () => [fixtureCommand({ target: "selection" })] })
  const selection = [book, { ...book, id: "2" }]
  context.publish({ selection, focus: book })
  const review = client.prepare((await search())[0])!
  expect(review.targets).toEqual(selection)
  const remove = context.publish({ selection: [book, book] })
  expect(await review.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
  remove()
  expect(context.snapshot()).toMatchObject({ current: book, focus: book, selection })
})

it.each([{ route: "/other" }, { account: 2 }, { plugins: [] }, { accessVersion: "revoked" }])("withdraws old commands on %j", async (change) => {
  const { client, context, search } = setup()
  const review = client.prepare((await search())[0])!
  context.update({ ...scope, ...change })
  expect(await review.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
})

it("requires an enabled owner, ignores duplicate registrations and revokes loaded rows on unload", async () => {
  const { client, search, context } = setup({ commands: () => [fixtureCommand(), fixtureCommand()] })
  expect(await search()).toEqual([])
  const provider: Provider = { source: "browser", commands: () => [fixtureCommand({ target: "global" })] }
  const remove = registerActions("author", "work", { default: provider })!
  onTestFinished(remove)
  expect(await search()).toEqual([])
  context.update({ ...scope, plugins: ["author"] })
  expect(registerActions("author", "work", { default: provider })).toBeUndefined()
  const [row] = await search()
  const review = client.prepare(row)!
  remove()
  expect(await review.execute(true)).toBeUndefined()
  expect(await search()).toEqual([])
})

it("isolates a failing provider and omits hidden or disabled commands from execution", async () => {
  const remove = registerActions("action_library", "broken", async () => {
    throw new Error("offline")
  })!
  onTestFinished(remove)
  const { client, search } = setup({
    commands: () => [fixtureCommand({ eligible: () => "On hold" }), fixtureCommand({ key: "hidden", eligible: () => false })]
  })
  const rows = await search()
  expect(rows).toMatchObject([{ disabled: "On hold" }])
  expect(client.prepare(rows[0])).toBeUndefined()
})

it("only accepts the most recent explicit lookup and drops late responses even when cancellation is ignored", async () => {
  let finish!: (choices: Choice[]) => void
  const late = new Promise<Choice[]>((resolve) => {
    finish = resolve
  })
  const choice = { ...book, label: "Book" }
  const { client, search, signal } = setup({
    commands: () => [fixtureCommand({ target: "explicit" })],
    lookup: async (_, query) => (query === "old" ? late : [choice])
  })
  const [row] = await search()
  const old = client.lookup(row, "old", signal)
  const [selected] = await client.lookup(row, "new", signal)
  finish([{ ...choice, id: "2" }])
  expect(await old).toEqual([])
  expect(client.prepare(row, null, { ...selected })).toBeUndefined()
  expect(client.prepare(row, null, selected)?.targets).toEqual([choice])
})

it("intersects server visibility with the owner module and passes cancellation through lookup", async () => {
  const { client, search, signal, context } = setup({
    source: "server",
    commands: () => [fixtureCommand({ target: "explicit" }), fixtureCommand({ key: "hidden" })]
  })
  vi.mocked(postJson).mockResolvedValueOnce({ rows: [{ key: "renew" }] })
  const rows = await search()
  expect(rows.map((row) => row.key)).toEqual(["renew"])
  vi.mocked(postJson).mockImplementationOnce(() => new Promise(() => {}))
  const lookup = client.lookup(rows[0], "", signal)
  context.publish({ focus: book })
  expect(await lookup).toEqual([])
  expect(vi.mocked(postJson).mock.lastCall?.[2]?.aborted).toBe(true)
})

it("hands protected commands to the dedicated owner without passing form data", async () => {
  const { client, search } = setup({
    commands: () => [{ ...fixtureCommand(), flow: "protected", handoff: async ({ targets }) => ({ status: "handoff", message: targets[0].id }) }]
  })
  const review = client.prepare((await search())[0])!
  expect(await review.execute()).toEqual({ status: "handoff", message: book.id })
})

it("ignores a stale discovery after the plugin is removed during loading", async () => {
  const { search } = setup()
  let finish!: () => void
  let started!: () => void
  const loading = new Promise<void>((resolve) => {
    started = resolve
  })
  const remove = registerActions("action_library", "late", async () => {
    started()
    await new Promise<void>((resolve) => {
      finish = resolve
    })
    return { default: { source: "browser", commands: () => [fixtureCommand()] } }
  })!
  const pending = search()
  await loading
  remove()
  finish()
  expect(await pending).toEqual([])
  expect((await search()).map((row) => row.id)).toEqual(["action_library.loans.renew"])
})

it("binds form confirmation to the reviewed input and every selected revision", async () => {
  const prepare = adapter(
    (input) => {
      if (!input || typeof input !== "object" || !("days" in input) || typeof input.days !== "number") throw new TypeError()
      return input as { days: number }
    },
    async ({ targets }, input) => ({ status: "completed", message: targets.map((t) => t.revision + "+" + input.days).join(",") })
  )
  const { client, context, search } = setup({ commands: () => [fixtureCommand({ flow: "form-confirmation", target: "selection", prepare })] })
  context.publish({ selection: [book, { ...book, id: "2", revision: "4" }] })
  const [row] = await search()
  expect(() => client.prepare(row, {})).toThrow(TypeError)
  const form = { days: 3 }
  const review = client.prepare(row, form)!
  form.days = 7
  expect(await review.execute()).toBeUndefined()
  expect(await review.execute(true)).toMatchObject({ message: "1+3,4+3" })
})

it("retires a confirmation even when the next lookup returns the same cached choice", async () => {
  const cached = { ...book, label: "Book" }
  const { client, search, signal } = setup({
    commands: () => [fixtureCommand({ target: "explicit" })],
    lookup: async () => [cached]
  })
  const [row] = await search()
  const [first] = await client.lookup(row, "b", signal)
  const old = client.prepare(row, null, first)!
  const [second] = await client.lookup(row, "book", signal)
  expect(await old.execute(true)).toBeUndefined()
  expect(client.prepare(row, null, first)).toBeUndefined()
  expect(await client.prepare(row, null, second)!.execute(true)).toMatchObject({ status: "completed" })
})

it("keeps dedicated menus scoped to their enabled owner even when another provider matches", async () => {
  const { client, search, context } = setup(
    { commands: () => [fixtureCommand({ target: "global" })] },
    { local: { owner: "action_library.loans", failed: vi.fn() } }
  )
  const remove = registerActions("author", "works", { default: { source: "browser", commands: () => [fixtureCommand({ target: "global" })] } })!
  onTestFinished(remove)
  context.update({ ...scope, plugins: ["author", "action_library"] })
  expect((await search()).map((row) => row.id)).toEqual(["action_library.loans.renew"])
  expect(await client.search("", new AbortController().signal, { include: (id) => id === "author.works" })).toEqual([])
  context.update({ ...scope, plugins: ["author"] })
  expect(await search()).toEqual([])
})

it("reports partial discovery while keeping healthy commands usable", async () => {
  const remove = registerActions("action_library", "offline", async () => {
    throw new Error("offline")
  })!
  onTestFinished(remove)
  const { client, signal } = setup()
  const onIncomplete = vi.fn()
  const [row] = await client.search("renew", signal, { onIncomplete })
  expect(onIncomplete).toHaveBeenCalled()
  expect(await client.prepare(row)?.execute(true)).toMatchObject({ status: "completed" })

  const scopedFailure = vi.fn()
  const [available] = await client.search("renew", signal, { include: (id) => id === "action_library.loans", onIncomplete: scopedFailure })
  expect(available.label).toBe("Renew loan")
  expect(scopedFailure).not.toHaveBeenCalled()
})

it("uses each provider's revision of the same current record for discovery and review", async () => {
  const { context, client, search } = setup()
  const remove = registerActions("action_library", "admin", {
    default: { source: "server", commands: () => [fixtureCommand()] }
  })!
  onTestFinished(remove)
  context.publish({ current: { ...book, revisions: { "action_library.admin": "with-dependencies" } } })
  const admin = { ...book, revision: "with-dependencies" }
  vi.mocked(postJson).mockResolvedValue({ rows: [{ key: "renew" }] })
  const rows = await search()
  expect(vi.mocked(postJson).mock.calls[0][1]).toMatchObject({ provider: "action_library.admin", current: admin })
  expect(client.prepare(rows.find((row) => row.id === "action_library.admin.renew")!)?.targets).toEqual([admin])
  expect(client.prepare(rows.find((row) => row.id === "action_library.loans.renew")!)?.targets).toEqual([book])
})
