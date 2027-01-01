import { renderHook, waitFor } from "@testing-library/react"
import { StrictMode } from "react"
import { afterEach, expect, it, vi } from "vitest"
import { postJson } from "../../api/client"
import { NavigationClient } from "../../navigation/client"
import type { Manifest, Target } from "../../navigation/types"
import { useNavigationVisits } from "./useNavigationVisits"

vi.mock("../../api/client", async (original) => ({ ...(await original<typeof import("../../api/client")>()), postJson: vi.fn() }))
const api = vi.mocked(postJson)
const manifest: Manifest = {
  scope: "account",
  tabs: [],
  providers: [
    {
      id: "library.books",
      plugin: "library",
      owns: ["slug:BOOK"],
      routes: ["/books/:id", "/books?smart_folder_id=:folder_id"],
      order: 1,
      minQueryLength: 2,
      categories: ["navigation"]
    }
  ]
}
const book: Target = { id: "slug:BOOK:2", owner: "library.books", title: "Private", category: "navigation", url: "/books/2" }
let client: NavigationClient
function setup(active = manifest) {
  client = new NavigationClient(() => active, vi.fn())
  api.mockResolvedValue({})
  return renderHook(({ path, search }) => useNavigationVisits(client, { ...active }, path, search), {
    wrapper: StrictMode,
    initialProps: { path: "/books/1", search: "?query=private" }
  })
}
afterEach(() => {
  client.dispose()
  vi.restoreAllMocks()
  api.mockReset()
  vi.unstubAllGlobals()
})

it("counts committed foreground destinations once and sends only the stable selector and explicit identity", async () => {
  const { result, rerender } = setup()
  rerender({ path: "/books/1/", search: "?query=secret" })
  result.current(book, false)
  expect(api.mock.calls.map((call) => call[1])).toEqual([{ scope: "account", foreground: true, navigation_route: "/books/1" }])
  rerender({ path: "/books/2", search: "?message=10" })
  rerender({ path: "/books/2", search: "?message=20" })
  rerender({ path: "/books", search: "?query=private&smart_folder_id=9" })
  await waitFor(() =>
    expect(api.mock.calls.slice(1).map((call) => call[1])).toEqual([
      { scope: "account", foreground: true, navigation_route: "/books/2", id: book.id, owner: book.owner },
      { scope: "account", foreground: true, navigation_route: "/books?smart_folder_id=9" }
    ])
  )
})

it("skips reloads and hidden renders and distinguishes an explicit new-tab pick from a foreground visit", () => {
  vi.stubGlobal("performance", { getEntriesByType: () => [{ type: "reload" }], now: () => 0 })
  const { result, rerender } = setup()
  const visibility = vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden")
  rerender({ path: "/books/2", search: "" })
  visibility.mockReturnValue("visible")
  rerender({ path: "/books/2", search: "" })
  expect(api).not.toHaveBeenCalled()
  result.current(book, true)
  expect(api.mock.calls.map((call) => call[1])).toEqual([{ scope: "account", foreground: false, navigation_route: "/books/2", id: book.id, owner: book.owner }])
})

it("keeps a resolved record selector through polling without copying the search or counting the parent", async () => {
  const { result, rerender } = setup()
  const selection = { ...book, url: "/books/1?edition_id=2" }
  result.current(selection, false)
  rerender({ path: "/books/1", search: "?edition_id=2&query=secret" })
  rerender({ path: "/books/1", search: "?edition_id=2&query=updated" })
  result.current(selection, false)
  await waitFor(() =>
    expect(api.mock.calls.slice(1).map((call) => call[1])).toEqual([
      { scope: "account", foreground: true, navigation_route: selection.url, id: book.id, owner: book.owner },
      { scope: "account", foreground: false, navigation_route: selection.url, id: book.id, owner: book.owner }
    ])
  )
})

it("tracks ordinary changes between declared repository records without forwarding filters or anchors", async () => {
  const path = "/repositories/4/plugin/books"
  const provider = { ...manifest.providers[0], routes: ["/repositories/:id/plugin/books"], recordSelector: { tab: "books", param: "book_id" } }
  const { rerender } = setup({ ...manifest, providers: [provider] })
  for (const search of ["?book_id=7&q=private", "?message_id=11&book_id=7", "?book_id=8&query=private"]) rerender({ path, search })
  await waitFor(() =>
    expect(api.mock.calls.map(([, body]) => body)).toEqual(
      [7, 8].map((id) => ({
        scope: "account",
        navigation_route: path + "?book_id=" + id,
        foreground: true
      }))
    )
  )
})

it("serializes slow transitions and reads the latest history when the popup opens mid-write", async () => {
  const writes: string[] = []
  let release!: () => void
  const stalled = new Promise<void>((resolve) => {
    release = resolve
  })
  api
    .mockImplementationOnce(async () => {
      await stalled
      writes.push("first")
      return {}
    })
    .mockImplementationOnce(async () => {
      writes.push("second")
      return {}
    })
    .mockImplementationOnce(async () => ({
      scope: "account",
      targets: [],
      recents: writes.at(-1) === "second" ? [book] : [],
      failed: false
    }))
  const { rerender } = setup()
  rerender({ path: "/books/2", search: "" })
  const snapshot = client.favorites(new AbortController().signal)
  release()
  expect((await snapshot)?.recents).toEqual([book])
  expect(writes).toEqual(["first", "second"])
})
