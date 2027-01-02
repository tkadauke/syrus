import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { I18nextProvider } from "react-i18next"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import manifest from "../../../../spec/fixtures/actions/inventory.json"
import { ActionScope, useActionPublisher } from "../ActionScope"
import { actionHarness, book, fixtureCommand, scope } from "../testing"
import { registerActions } from "../providers"
import { InventoryHost, InventoryTrigger } from "./entry"
import i18n from "../../i18n"
import { postJson } from "../../api/client"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn() }))

function Publisher({ current }: { current?: typeof book }) {
  useActionPublisher({ current })
  return (
    <>
      <InventoryHost />
      <InventoryTrigger collapsed={false} onOpen={() => {}} />
    </>
  )
}
function app(plugins = scope.plugins, current: typeof book | null = book) {
  return (
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: plugins } }}>
        <Publisher current={current ?? undefined} />
      </ActionScope>
    </MemoryRouter>
  )
}

function setup() {
  const harness = actionHarness({
    source: "browser",
    commands: () => [
      fixtureCommand({ eligible: () => "On hold", inventory: [12] }),
      fixtureCommand({ key: "private", label: "Private operation", eligible: () => false })
    ]
  })
  onTestFinished(harness.dispose)
  return harness
}

it("maps 701 in the frozen 742-ID manifest to a discoverable, cancellable global command", async () => {
  expect(manifest.map((row) => row.id)).toEqual(Array.from({ length: 742 }, (_, i) => i + 1))
  const { search, client, context } = setup()
  const [browse] = (await search("browse action inventory")).filter((row) => row.inventory.includes(701))
  expect(browse).toMatchObject({ group: manifest[700].group, label: manifest[700].label, flow: "direct", target: "global" })
  expect(await client.prepare(browse)!.execute()).toEqual({ status: "cancelled" })
  render(app())
  const stale = client.prepare((await search("browse action inventory"))[0])!
  context.update({ ...scope, account: 0 })
  expect(await stale.execute()).toBeUndefined()
  expect(await search()).toEqual([])
  expect(screen.queryByRole("dialog")).toBeNull()
  context.update(scope)
  await act(async () => {
    expect(await client.prepare((await search("browse action inventory"))[0])!.execute()).toEqual({ status: "completed" })
  })
  await waitFor(() => expect(screen.getByRole("searchbox")).toHaveFocus())
  fireEvent.keyDown(document, { key: "Escape" })
  expect(screen.queryByRole("dialog")).toBeNull()
})

it("uses the localized application name in the inventory breadcrumb", async () => {
  await i18n.loadNamespaces(["nav", "common"])
  const locale = i18n.cloneInstance({ forkResourceStore: true })
  locale.addResource("en", "common", "app_name", "Example workspace")
  render(<I18nextProvider i18n={locale}>{app()}</I18nextProvider>)
  fireEvent.click(await screen.findByRole("button", { name: "Action inventory" }))
  expect(await screen.findByText("Example workspace / Actions")).toBeVisible()
})

it("filters the authorized inventory, expands without executing, resets and withdraws unloaded commands", async () => {
  const harness = setup()
  const view = render(app())
  fireEvent.click(screen.getByRole("button", { name: "Action inventory" }))
  const row = await screen.findByRole("button", { name: /Renew loan/ })
  expect(row).toHaveTextContent("On hold")
  expect(screen.queryByText("Private operation")).toBeNull()
  fireEvent.click(row)
  expect(row).toHaveAttribute("aria-expanded", "true")
  expect(screen.getByText(/Review the target/)).toBeVisible()
  fireEvent.click(row)
  expect(row).toHaveAttribute("aria-expanded", "false")
  fireEvent.change(screen.getByRole("searchbox"), { target: { value: "012 EXTEND hold" } })
  expect(screen.queryByText("Browse action inventory")).toBeNull()
  expect(screen.getByText("Renew loan")).toBeVisible()
  fireEvent.change(screen.getByLabelText("Context"), { target: { value: "Global" } })
  expect(screen.getByText("No matching actions.")).toBeVisible()
  expect(screen.getByText(/Export CSV/)).toBeDisabled()
  fireEvent.click(screen.getByText("Clear filters"))
  expect(screen.getByText("Browse action inventory")).toBeVisible()
  fireEvent.change(screen.getByLabelText("Owner"), { target: { value: "Core" } })
  expect(screen.queryByText("Renew loan")).toBeNull()
  fireEvent.click(screen.getByText("Reset"))
  expect(screen.getByText("Renew loan")).toBeVisible()
  view.rerender(app(scope.plugins, null))
  await screen.findByText("Browse action inventory")
  expect(screen.queryByText("Renew loan")).toBeNull()
  view.rerender(app())
  await screen.findByText("Renew loan")
  act(() => harness.dispose())
  await screen.findByText("Browse action inventory")
  expect(screen.queryByText("Renew loan")).toBeNull()
  view.rerender(app([]))
  expect(screen.queryByRole("dialog")).toBeNull()
})

it("exports only matching server-visible rows and escapes spreadsheet formulas, quotes and line breaks", async () => {
  const remove = registerActions("action_library", "exports", {
    default: {
      source: "server",
      commands: () => [
        fixtureCommand({ label: '  =SUM(1,2)"\nline', group: "+Books", aliases: ["private-alias"] }),
        fixtureCommand({ key: "secret", label: "Denied" })
      ]
    }
  })!
  onTestFinished(remove)
  vi.mocked(postJson).mockResolvedValue({ rows: [{ key: "renew", disabled: "\t@blocked" }], failed: false })
  let file!: Blob
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {})
  vi.stubGlobal(
    "URL",
    class extends URL {
      static createObjectURL(blob: Blob) {
        file = blob
        return "blob:inventory"
      }
      static revokeObjectURL() {}
    }
  )
  onTestFinished(() => {
    click.mockRestore()
    vi.unstubAllGlobals()
  })
  render(app())
  fireEvent.click(screen.getByText("Action inventory"))
  await screen.findByText(/SUM/)
  expect(screen.queryByText("Denied")).toBeNull()
  fireEvent.change(screen.getByLabelText("Group"), { target: { value: "+Books" } })
  fireEvent.click(screen.getByText(/Export CSV/))
  const content = await new Response(file.stream()).text()
  expect(content).toContain(`"'+Books","'  =SUM(1,2)""\nline","Current item","'\t@blocked"`)
  expect(content).not.toMatch(/Browse action inventory|Denied|private-alias|exports|Source|Method/)
  fireEvent.change(screen.getByRole("searchbox"), { target: { value: "action" } })
  fireEvent.focus(window)
  await screen.findByText(/SUM/)
  expect(screen.getByLabelText("Group")).toHaveDisplayValue("+Books")
  vi.mocked(postJson).mockResolvedValue({ rows: [], failed: false })
  fireEvent.focus(window)
  await screen.findByText("Browse action inventory")
  expect(screen.getByLabelText("Group")).toHaveDisplayValue("All groups")
  expect(screen.getByRole("searchbox")).toHaveValue("action")
  expect(screen.queryByText(/SUM/)).toBeNull()
  fireEvent.click(screen.getByText(/Export CSV/))
  const refreshed = await new Response(file.stream()).text()
  expect(refreshed).toContain("Browse action inventory")
  expect(refreshed).not.toMatch(/Books|SUM|blocked/)
})

it("includes additional provider batches beyond the palette limit without granting execution", async () => {
  const { client, signal } = setup()
  const remove = registerActions("action_library", "large", {
    default: { source: "browser", commands: () => Array.from({ length: 40 }, (_, i) => fixtureCommand({ key: "item" + i })) }
  })!
  onTestFinished(remove)
  const rows = await client.inventory(signal)
  expect(rows.filter((row) => row.id.startsWith("action_library.large."))).toHaveLength(40)
  expect(rows.some((row) => row.inventory.includes(701))).toBe(true)
  expect(client.prepare(rows.find((row) => row.inventory.includes(701))!)).toBeUndefined()
})

it("cancels pending discovery on dismissal and excludes disabled plugins on reopen", async () => {
  const remove = registerActions("action_library", "slow", { default: { source: "server", commands: () => [fixtureCommand()] } })!
  onTestFinished(remove)
  let signal: AbortSignal | undefined
  vi.mocked(postJson).mockImplementation((_url, _body, cancel) => {
    signal = cancel
    return new Promise(() => {})
  })
  const view = render(app())
  fireEvent.click(screen.getByText("Action inventory"))
  await waitFor(() => expect(signal).toBeDefined())
  fireEvent.click(screen.getByLabelText("Close inventory"))
  expect(signal?.aborted).toBe(true)
  vi.mocked(postJson).mockResolvedValue({ rows: [{ key: "renew", disabled: null }], failed: false })
  view.rerender(app([]))
  fireEvent.click(screen.getByText("Action inventory"))
  await screen.findByText("Browse action inventory")
  expect(screen.queryByText("Renew loan")).toBeNull()
})
