import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import { ApiError, postJson } from "../../api/client"
import { NavigationClient } from "../../navigation/client"
import type { Manifest, Target } from "../../navigation/types"
import { GoToDialog } from "./GoToDialog"
import { GoToLauncher } from "./GoToLauncher"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn() }))

const manifest: Manifest = {
  scope: "account",
  tabs: [],
  providers: [
    {
      id: "library.items",
      plugin: "library",
      categories: ["navigation", "jobs"],
      minQueryLength: 20,
      order: 0,
      owns: ["entity:library.item"],
      routes: ["/items/:id"]
    }
  ]
}
const item = (title: string, category: Target["category"] = "navigation"): Target => ({
  id: "entity:library.item:" + title,
  owner: "library.items",
  title,
  url: "/items/" + title,
  category
})
const alpha = item("Alpha")
const beta = item("Beta", "jobs")
const reply = (...rows: Target[]) => ({
  scope: manifest.scope,
  revision: "current",
  failed: false,
  targets: rows.map((target, index) => ({ ...target, position: index + 1 }))
})
const api = vi.mocked(postJson)
const clients: NavigationClient[] = []
afterEach(() => {
  clients.splice(0).forEach((client) => client.dispose())
  api.mockReset()
})

function setup(targets = [alpha, beta]) {
  const client = new NavigationClient(() => manifest, vi.fn())
  clients.push(client)
  const navigate = vi.fn()
  const onClose = vi.fn()
  render(<GoToDialog open persistFavorites manifest={manifest} client={client} navigate={navigate} onClose={onClose} prefix="" targets={targets} />)
  return { input: screen.getByRole("combobox"), navigate, onClose }
}

it("stars a search hit without opening it, deduplicates browse groups and filters by tab", async () => {
  api.mockResolvedValueOnce(reply()).mockResolvedValueOnce(reply(beta)).mockResolvedValueOnce(reply())
  const { input, navigate } = setup([alpha, { ...beta, deepLink: "/items/Beta#excerpt", excerpt: "Beta" }])
  fireEvent.change(input, { target: { value: "Beta" } })
  const button = await screen.findByRole("button", { name: "Favorite Beta" })
  await waitFor(() => expect(button).toBeEnabled())
  fireEvent.keyDown(input, { key: "F6" })
  expect(button).toHaveFocus()
  fireEvent.click(button)
  expect(await screen.findByRole("button", { name: "Unfavorite Beta", pressed: true })).toBeInTheDocument()
  expect(api.mock.calls.at(-1)?.[1]).toEqual({ scope: manifest.scope, operation: "add", id: beta.id, owner: beta.owner })
  fireEvent.change(input, { target: { value: "" } })
  expect(screen.getAllByRole("option")[0]).toHaveTextContent("Beta")
  fireEvent.click(screen.getByRole("button", { name: "Navigation" }))
  expect(screen.queryByText("Favorites")).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Jobs" }))
  expect(screen.getByRole("option")).toHaveTextContent("Beta")
  expect(screen.queryByRole("button", { name: "Edit" })).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Unfavorite Beta" }))
  await waitFor(() => expect(screen.queryByText("Favorites")).toBeNull())
  expect(navigate).not.toHaveBeenCalled()
})

it("edits with keyboard, touch buttons and drag, and leaves edit before closing", async () => {
  api
    .mockResolvedValueOnce(reply(alpha, beta))
    .mockResolvedValueOnce(reply(beta, alpha))
    .mockResolvedValueOnce(reply(alpha, beta))
    .mockResolvedValueOnce(reply(beta, alpha))
  const { input, navigate, onClose } = setup([alpha, beta, item("Gamma")])
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
  expect(screen.queryByText("Gamma")).toBeNull()
  fireEvent.keyDown(input, { key: "Enter" })
  fireEvent.keyDown(input, { key: "ArrowDown", shiftKey: true })
  expect(await screen.findByText("Moved Alpha to position 2.")).toBeInTheDocument()
  expect(screen.getAllByRole("option")[0]).toHaveTextContent("Beta")
  expect(api.mock.calls.at(-1)?.[1]).toMatchObject({ operation: "order", ids: [beta.id, alpha.id], revision: "current" })
  fireEvent.click(screen.getByRole("button", { name: "Move Alpha up" }))
  await screen.findByText("Moved Alpha to position 1.")
  const [first, second] = screen.getAllByRole("option")
  fireEvent.dragStart(first, { dataTransfer: { setData: vi.fn() } })
  fireEvent.drop(second)
  await waitFor(() => expect(screen.getAllByRole("option")[0]).toHaveTextContent("Beta"))
  fireEvent.keyDown(input, { key: "Escape" })
  expect(screen.getByText("Gamma")).toBeInTheDocument()
  expect(onClose).not.toHaveBeenCalled()
  expect(navigate).not.toHaveBeenCalled()
  fireEvent.keyDown(input, { key: "Escape" })
  expect(onClose).toHaveBeenCalled()
})

it("refreshes after a stale write and drops inaccessible favorites on focus", async () => {
  api
    .mockResolvedValueOnce(reply(alpha))
    .mockRejectedValueOnce(new ApiError("conflict", { status: 412 }))
    .mockResolvedValueOnce(reply(beta, alpha))
    .mockResolvedValueOnce(reply())
  setup([])
  fireEvent.click(await screen.findByRole("button", { name: "Unfavorite Alpha" }))
  expect(await screen.findByRole("alert")).toBeInTheDocument()
  const group = await screen.findByRole("group", { name: "Favorites" })
  expect(within(group).getAllByRole("option")[0]).toHaveTextContent("Beta")
  fireEvent.focus(window)
  await waitFor(() => expect(screen.queryByText("Favorites")).toBeNull())
  expect(screen.queryByRole("option")).toBeNull()
})

it("keeps all favorites in the saved order, including those beyond the search cap", async () => {
  const rows = Array.from({ length: 60 }, (_, i) => item("Shelf" + i))
  api.mockResolvedValueOnce(reply(...rows))
  setup(rows)
  const favorites = await screen.findByRole("group", { name: "Favorites" })
  expect(
    within(favorites)
      .getAllByRole("option")
      .map((row) => row.textContent)
  ).toEqual(rows.map((row) => row.title))
  expect(screen.queryByRole("group", { name: "Navigation" })).toBeNull()
})

it("withdraws a rejected scope instead of retaining stale favorite labels", async () => {
  api.mockResolvedValueOnce(reply(alpha)).mockRejectedValueOnce(new ApiError("changed", { status: 409 }))
  setup([])
  await screen.findByText("Alpha")
  fireEvent.focus(window)
  await waitFor(() => expect(screen.queryByText("Alpha")).toBeNull())
  expect(screen.queryByText("Favorites")).toBeNull()
})

it("saves a local sidebar hit under its server page identity and renders it only once", async () => {
  const page = { ...alpha, id: "page:core.plugin:library.books", owner: "core.pages", url: "/books" }
  const pages = { ...manifest.providers[0], id: page.owner, plugin: "core", owns: ["page:core.plugin"], routes: [page.url], pageIds: { [page.url]: page.id } }
  api.mockResolvedValueOnce(reply()).mockResolvedValueOnce(reply(page))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <GoToLauncher
        open
        admin={false}
        manifest={{ ...manifest, providers: [pages] }}
        navigate={vi.fn()}
        onOpenChange={vi.fn()}
        prefix=""
        pathname="/dashboard"
        featureFlags={{}}
        sidebarPages={[]}
        sidebarItems={[{ id: "books", label: page.title, to: page.url, order: 1, icon: null }]}
      />
    </QueryClientProvider>
  )
  const star = await screen.findByRole("button", { name: "Favorite Alpha" })
  await waitFor(() => expect(star).toBeEnabled())
  fireEvent.click(star)
  await screen.findByRole("button", { name: "Unfavorite Alpha" })
  expect(api.mock.calls.at(-1)?.[1]).toMatchObject({ id: page.id, owner: page.owner })
  expect(screen.getByRole("option")).toHaveTextContent("Alpha")
  expect(screen.queryByRole("group", { name: "Navigation" })).toBeNull()
})
