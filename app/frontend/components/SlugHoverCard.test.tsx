import { act, fireEvent, render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { Link, MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { SlugReferenceRegistryEntry } from "../lib/slugReferenceRegistry"
import { CopyableSlug } from "./CopyableSlug"
import { SlugHoverCard, SlugReferenceCard } from "./SlugHoverCard"

function mockMatchMedia(matches: boolean) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches: query.includes("(hover: hover) and (pointer: fine)") ? matches : query.includes("(hover: none) and (pointer: coarse)") ? !matches : false,
      media: query,
      onchange: null,
      addListener: vi.fn(),
      removeListener: vi.fn(),
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      dispatchEvent: vi.fn()
    }))
  })
}

function seedEpic(client: QueryClient, slug: string) {
  client.setQueryData(["epics", slug, "preview"], {
    epic: { display_number: slug, state: "open", title: "Preview " + slug, jobs_count: 0 },
    jobs: []
  })
}

function renderCard(kind: "job" | "epic" | "plugin", id: number, prefix?: string, overrides: Partial<SlugReferenceRegistryEntry> = {}) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: Infinity } } })
  const label = kind === "plugin" ? prefix : kind.toUpperCase()
  const slug = `${label}-${id}`
  if (kind === "job") qc.setQueryData(["jobs", String(id)], { job: { id, issue_title: "Job preview " + id, state: "open" } })
  if (kind === "epic") seedEpic(qc, slug)
  const entry = registryEntry({
    prefix: prefix ?? kind.toUpperCase(),
    type: kind === "plugin" ? "design_doc" : kind,
    pluginPreviewComponent: kind === "plugin" && prefix === "DOC" ? ({ id }: { id: number }) => <p>Document preview {id}</p> : null,
    ...overrides
  })
  const child = entry.linkable && entry.hrefTemplate ? (
    <Link to={`/${(prefix ?? kind).toLowerCase()}s/${id}`}>{slug}</Link>
  ) : (
    <CopyableSlug slug={slug} />
  )

  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter>
        <SlugReferenceCard entry={entry} id={id} slug={slug}>
          {child}
        </SlugReferenceCard>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function registryEntry(overrides: Partial<SlugReferenceRegistryEntry> & Pick<SlugReferenceRegistryEntry, "prefix" | "type">): SlugReferenceRegistryEntry {
  return {
    displayLabel: overrides.prefix,
    copyable: true,
    linkable: true,
    previewAvailable: true,
    linkifiesGeneratedText: true,
    hrefTemplate: "/refs/:id",
    mobileInteractionHints: { tap: "open", long_press: "copy" },
    pluginPreviewComponent: null,
    ...overrides
  }
}

describe("SlugReferenceCard on a touch / non-pointer device", () => {
  beforeEach(() => {
    mockMatchMedia(false)
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("renders children without opening from hover", async () => {
    vi.useFakeTimers()
    renderCard("job", 1)
    const link = screen.getByRole("link", { name: "JOB-1" })

    fireEvent.mouseEnter(link)
    await act(async () => { vi.runOnlyPendingTimers() })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
  })

  it("opens an action sheet on tap/click and dismisses it on outside pointer down", async () => {
    vi.useFakeTimers()
    renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })

    let clickResult = true
    await act(async () => {
      clickResult = fireEvent.click(link)
    })

    expect(clickResult).toBe(false)
    const dialog = screen.getByRole("dialog", { name: "Actions for JOB-42" })
    expect(dialog).toBeInTheDocument()
    expect(dialog).toHaveClass("rounded-t-2xl", "inset-x-2", "transition-[transform,opacity]", "motion-reduce:transition-none")
    expect(screen.getByRole("link", { name: "Open JOB-42" })).toHaveAttribute("href", "/refs/42")
    expect(screen.getByRole("button", { name: "Copy JOB-42" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /Job preview/ }).parentElement?.parentElement).toHaveClass("w-full", "[&>*]:!w-full")
    expect(screen.getByRole("button", { name: "Close" })).toContainHTML("svg")
    expect(screen.queryByText("Close")).not.toBeInTheDocument()

    await act(async () => {
      fireEvent.pointerDown(document.body)
    })

    expect(screen.getByRole("dialog", { name: "Actions for JOB-42" })).toHaveClass("translate-y-3", "opacity-0")
    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
    vi.useRealTimers()
  })

  it("opens the same action surface from Enter and dismisses it with Escape", async () => {
    vi.useFakeTimers()
    renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })

    await act(async () => {
      fireEvent.keyDown(link, { key: "Enter" })
    })

    expect(screen.getByRole("dialog", { name: "Actions for JOB-42" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open JOB-42" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()

    await act(async () => {
      fireEvent.keyDown(document, { key: "Escape" })
    })

    expect(screen.getByRole("dialog", { name: "Actions for JOB-42" })).toHaveClass("translate-y-3", "opacity-0")
    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
    vi.useRealTimers()
  })

  it("opens copy-only registered refs with an unavailable-preview state", async () => {
    renderCard("plugin", 5, "INSIGHT", { displayLabel: "Insight", hrefTemplate: null, linkable: false, previewAvailable: false })
    const button = screen.getByRole("button", { name: "Copy INSIGHT-5 to clipboard" })

    await act(async () => {
      fireEvent.click(button)
    })

    expect(screen.getByRole("dialog", { name: "Actions for INSIGHT-5" })).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Open INSIGHT-5" })).not.toBeInTheDocument()
    const copyAction = screen.getByRole("button", { name: "Copy INSIGHT-5" })
    expect(copyAction).toBeInTheDocument()
    expect(screen.getByText("No preview is available for this reference.")).toBeInTheDocument()
    expect(navigator.clipboard.writeText).not.toHaveBeenCalled()

    fireEvent.click(copyAction)
    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("INSIGHT-5")
  })

  it("opens copy-only registered refs from Space without copying inline", async () => {
    renderCard("plugin", 5, "INSIGHT", { displayLabel: "Insight", hrefTemplate: null, linkable: false, previewAvailable: false })
    const button = screen.getByRole("button", { name: "Copy INSIGHT-5 to clipboard" })

    await act(async () => {
      fireEvent.keyDown(button, { key: " " })
    })

    expect(screen.getByRole("dialog", { name: "Actions for INSIGHT-5" })).toBeInTheDocument()
    expect(navigator.clipboard.writeText).not.toHaveBeenCalled()
  })

  it("includes open actions for routed legacy slug wrappers", async () => {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: Infinity } } })
    qc.setQueryData(["jobs", "42"], { job: { id: 42, issue_title: "Job preview 42", state: "open" } })
    render(
      <QueryClientProvider client={qc}>
        <MemoryRouter>
          <SlugHoverCard id={42} kind="job">
            <Link to="/jobs/JOB-42">JOB-42</Link>
          </SlugHoverCard>
        </MemoryRouter>
      </QueryClientProvider>
    )

    await act(async () => {
      fireEvent.click(screen.getByRole("link", { name: "JOB-42" }))
    })

    expect(screen.getByRole("dialog", { name: "Actions for JOB-42" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open JOB-42" })).toHaveAttribute("href", "/jobs/JOB-42")
  })
})

describe("SlugReferenceCard when pointer media queries are unavailable", () => {
  beforeEach(() => {
    Object.defineProperty(window, "matchMedia", {
      configurable: true,
      value: undefined
    })
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })
  afterEach(() => vi.restoreAllMocks())

  it("preserves inline copy button behavior instead of assuming a touch device", () => {
    renderCard("plugin", 5, "INSIGHT", { displayLabel: "Insight", hrefTemplate: null, linkable: false, previewAvailable: false })

    fireEvent.click(screen.getByRole("button", { name: "Copy INSIGHT-5 to clipboard" }))

    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("INSIGHT-5")
    expect(screen.queryByRole("dialog", { name: "Actions for INSIGHT-5" })).not.toBeInTheDocument()
  })
})

describe("SlugReferenceCard on a pointer:fine device", () => {
  beforeEach(() => {
    mockMatchMedia(true)
    vi.useFakeTimers()
  })
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("renders children wrapped in an inline span", () => {
    renderCard("job", 1)
    const link = screen.getByRole("link", { name: "JOB-1" })
    expect(link.parentElement?.tagName).toBe("SPAN")
  })

  it("does not show the card immediately on mouse enter", () => {
    renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })
    fireEvent.mouseEnter(link)
    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
  })

  it("shows the job card after 300ms delay", async () => {
    renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })
    fireEvent.mouseEnter(link)

    await act(async () => {
      vi.advanceTimersByTime(300)
    })

    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Job preview 42" })).toHaveAttribute("href", "/jobs/42")
  })

  it("constrains the floating card width to the viewport", async () => {
    renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })
    fireEvent.mouseEnter(link)

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByRole("link", { name: /Job preview/ }).parentElement?.parentElement).toHaveClass("[&>*]:max-w-[calc(100vw-1rem)]")
  })

  it("shows the epic card for kind=epic", async () => {
    renderCard("epic", 7)
    const link = screen.getByRole("link", { name: "EPIC-7" })
    fireEvent.mouseEnter(link)

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByRole("link", { name: "Preview EPIC-7" })).toHaveAttribute("href", "/epics/EPIC-7")
  })

  it("passes the canonical slug to registry-backed epic previews", async () => {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: Infinity } } })
    seedEpic(qc, "EPIC-51")
    const entry = registryEntry({ prefix: "EPIC", type: "epic", hrefTemplate: "/epics/EPIC-:id" })

    render(
      <QueryClientProvider client={qc}>
        <MemoryRouter>
          <SlugReferenceCard entry={entry} id={51} slug="EPIC-51">
            <Link to="/epics/EPIC-51">EPIC-51</Link>
          </SlugReferenceCard>
        </MemoryRouter>
      </QueryClientProvider>
    )

    const link = screen.getByRole("link", { name: "EPIC-51" })
    fireEvent.mouseEnter(link)

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByRole("link", { name: "Preview EPIC-51" })).toHaveAttribute("href", "/epics/EPIC-51")
  })

  it("shows the plugin-provided doc card for kind=plugin, prefix=DOC", async () => {
    renderCard("plugin", 20, "DOC")
    const link = screen.getByRole("link", { name: "DOC-20" })
    fireEvent.mouseEnter(link)

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByText("Document preview 20")).toBeVisible()
  })

  it("cancels open timer when mouse leaves before 300ms", async () => {
    renderCard("job", 1)
    const link = screen.getByRole("link", { name: "JOB-1" })
    fireEvent.mouseEnter(link)
    fireEvent.mouseLeave(link)

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
  })

  it("closes the card on mouse leave from the reference span", async () => {
    renderCard("job", 1)
    const link = screen.getByRole("link", { name: "JOB-1" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })
    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()

    fireEvent.mouseLeave(link)
    // Advance past the 100ms close grace period
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
  })

  it("keeps the card open when mouse moves to the floating card", async () => {
    renderCard("job", 1)
    const link = screen.getByRole("link", { name: "JOB-1" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    const card = screen.getByRole("link", { name: /Job preview/ })
    // Mouse leaves reference but enters floating — grace period cancelled
    fireEvent.mouseLeave(link)
    fireEvent.mouseEnter(card)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()
  })

  it("closes the card when mouse leaves the floating card", async () => {
    renderCard("job", 1)
    const link = screen.getByRole("link", { name: "JOB-1" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    // handleFloatingLeave calls setIsOpen(false) directly — no timer needed
    const card = screen.getByRole("link", { name: /Job preview/ })
    await act(async () => {
      fireEvent.mouseLeave(card)
    })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
  })

  it("does not warn or render a stale portal when unmounted before the open timer fires", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    const { unmount } = renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })
    fireEvent.mouseEnter(link)

    unmount()

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: /Job preview/ })).not.toBeInTheDocument()
    expect(errorSpy).not.toHaveBeenCalled()
    errorSpy.mockRestore()
  })

  it("does not warn or render a stale portal when unmounted before the close timer fires", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    const { unmount } = renderCard("job", 42)
    const link = screen.getByRole("link", { name: "JOB-42" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })
    expect(screen.getByRole("link", { name: /Job preview/ })).toBeInTheDocument()

    fireEvent.mouseLeave(link)
    unmount()

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(errorSpy).not.toHaveBeenCalled()
    errorSpy.mockRestore()
  })
})
