import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { diffChange, diffPayload, versionEntry, versionsPayload } from "../monitorsFixtures"
import { VersionDiff, VersionsPanel } from "./VersionsPanel"

function wrap(node: React.ReactNode) {
  return <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>{node}</QueryClientProvider>
}

function mockApi(versions = versionsPayload(), diff = diffPayload()) {
  return vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = String(input)
    return Promise.resolve(jsonResponse(url.includes("/diff") ? diff : versions))
  })
}

afterEach(() => vi.restoreAllMocks())

describe("VersionsPanel", () => {
  it("lists versions newest first, marking the current and the pending ones", async () => {
    mockApi()

    render(wrap(<VersionsPanel monitorId={1} />))

    const list = await screen.findByRole("list", { name: "Versions" })
    const items = within(list).getAllByRole("listitem")
    expect(items.map((item) => item.getAttribute("data-version"))).toEqual(["3", "2", "1"])
    expect(within(items[0]).getByText("Pending approval")).toBeInTheDocument()
    expect(within(items[0]).getByText(/2 changes · 1 loosening/)).toBeInTheDocument()
    expect(within(items[1]).getByText("Current")).toBeInTheDocument()
    expect(within(items[2]).queryByText("Pending approval")).toBeNull()
  })

  it("diffs the newest version against the one before it and re-diffs when another version is chosen", async () => {
    const fetchSpy = mockApi()

    render(wrap(<VersionsPanel monitorId={1} />))

<<<<<<< HEAD
    expect(
      await within(await screen.findByRole("group", { name: "Compare versions" })).findByRole("region", { name: "Changes from version 2 to version 3" })
    ).toBeInTheDocument()
=======
    expect(await screen.findByRole("region", { name: "Changes from version 2 to version 3" })).toBeInTheDocument()
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
    expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("/monitors/1/diff?from=2&to=3"), expect.anything())

    fireEvent.change(screen.getByLabelText("From"), { target: { value: "1" } })
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("/monitors/1/diff?from=1&to=3"), expect.anything()))
  })

  it("marks a pending version in the pickers", async () => {
    mockApi()

    render(wrap(<VersionsPanel monitorId={1} />))

    expect(await screen.findAllByRole("option", { name: "Version 3 (Pending approval)" })).toHaveLength(2)
  })

  it("has nothing to compare with a single version", async () => {
    mockApi({ versions: [versionEntry({ number: 1, current: true })] })

    render(wrap(<VersionsPanel monitorId={1} />))

    expect(await screen.findByText(/only one version/)).toBeInTheDocument()
    expect(screen.queryByLabelText("From")).toBeNull()
  })
})

describe("VersionDiff", () => {
  it("shows each change with what it was and what it became, flagging the loosening ones", async () => {
    mockApi()

    render(wrap(<VersionDiff from={2} monitorId={1} to={3} />))

    const region = await screen.findByRole("region", { name: "Changes from version 2 to version 3" })
    expect(within(region).getByText("Loosens a check")).toBeInTheDocument()
    const entries = within(region).getAllByRole("listitem")
    expect(entries).toHaveLength(2)
    expect(entries[0]).toHaveAttribute("data-change-kind", "assertion_removed")
    expect(entries[0]).toHaveAttribute("data-loosening", "true")
    expect(within(entries[0]).getByText("Assertion removed")).toBeInTheDocument()
    expect(within(entries[0]).getByText("steps / health / fast")).toBeInTheDocument()
    expect(within(entries[0]).getByText("Loosening")).toBeInTheDocument()
    expect(within(entries[0]).getByText("Before")).toBeInTheDocument()
    expect(within(entries[0]).queryByText("After")).toBeNull()
    expect(entries[1]).toHaveAttribute("data-loosening", "false")
    expect(within(entries[1]).queryByText("Loosening")).toBeNull()
    expect(within(entries[1]).getByText("After")).toBeInTheDocument()
  })

  it("says the versions are identical when nothing changed", async () => {
    mockApi(versionsPayload(), diffPayload({ changes: [], loosening: false }))

    render(wrap(<VersionDiff from={1} monitorId={1} to={2} />))

    expect(await screen.findByText("These versions are identical.")).toBeInTheDocument()
    expect(screen.queryByText("Loosens a check")).toBeNull()
  })

  it("falls back to the raw kind for a change it has no copy for", async () => {
    mockApi(versionsPayload(), diffPayload({ changes: [diffChange({ kind: "brand_new_kind", loosening: false })] }))

    render(wrap(<VersionDiff from={1} monitorId={1} to={2} />))

    expect(await screen.findByText("brand_new_kind")).toBeInTheDocument()
  })

  it("reports a failed load", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ error: "x" }, 404)))

    render(wrap(<VersionDiff from={1} monitorId={1} to={2} />))

    expect(await screen.findByText("Unable to load the diff.")).toBeInTheDocument()
  })
})
