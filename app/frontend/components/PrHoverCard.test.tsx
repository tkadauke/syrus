import { act, fireEvent, render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { PrHoverCard } from "./PrHoverCard"

function mockMatchMedia(matches: boolean) {
  Object.defineProperty(window, "matchMedia", {
    writable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches,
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

function renderCard(jobId = 42, prNumber = 99, prUrl = "https://github.com/owner/repo/pull/99") {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: Infinity } } })
  qc.setQueryData(["jobs", String(jobId)], { job: { id: jobId, issue_title: "Fix preview", state: "implemented" } })
  return render(
    <QueryClientProvider client={qc}>
      <MemoryRouter>
        <PrHoverCard jobId={jobId} prNumber={prNumber} prUrl={prUrl}>
          <a href={prUrl}>PR #{prNumber}</a>
        </PrHoverCard>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("PrHoverCard on a touch / non-pointer device", () => {
  beforeEach(() => mockMatchMedia(false))
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("renders children without opening a card on hover", () => {
    renderCard()
    vi.useFakeTimers()
    fireEvent.mouseEnter(screen.getByRole("link", { name: "PR #99" }))
    act(() => {
      vi.runOnlyPendingTimers()
    })
    expect(screen.queryByRole("link", { name: "Fix preview" })).not.toBeInTheDocument()
  })
})

describe("PrHoverCard on a pointer:fine device", () => {
  beforeEach(() => {
    mockMatchMedia(true)
    vi.useFakeTimers()
  })
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("renders children wrapped in an inline span", () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    expect(link.parentElement?.tagName).toBe("SPAN")
  })

  it("does not show the card immediately on mouse enter", () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)
    expect(screen.queryByRole("link", { name: "Fix preview" })).not.toBeInTheDocument()
  })

  it("shows the preview card after 300ms delay", async () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)

    await act(async () => {
      vi.advanceTimersByTime(300)
    })

    expect(screen.getByRole("link", { name: "Fix preview" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Fix preview" })).toHaveAttribute("href", "/jobs/42")
    expect(screen.getByRole("button", { name: "Copy PR #99 to clipboard" })).toBeInTheDocument()
  })

  it("cancels open timer when mouse leaves before 300ms", async () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)
    fireEvent.mouseLeave(link)

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: "Fix preview" })).not.toBeInTheDocument()
  })

  it("closes the card on mouse leave from the reference span", async () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })
    expect(screen.getByRole("link", { name: "Fix preview" })).toBeInTheDocument()

    fireEvent.mouseLeave(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: "Fix preview" })).not.toBeInTheDocument()
  })

  it("keeps the card open when mouse moves to the floating card", async () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    const card = screen.getByRole("link", { name: "Fix preview" })
    fireEvent.mouseLeave(link)
    fireEvent.mouseEnter(card)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.getByRole("link", { name: "Fix preview" })).toBeInTheDocument()
  })

  it("closes the card when mouse leaves the floating card", async () => {
    renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    const card = screen.getByRole("link", { name: "Fix preview" })
    await act(async () => {
      fireEvent.mouseLeave(card)
    })

    expect(screen.queryByRole("link", { name: "Fix preview" })).not.toBeInTheDocument()
  })

  it("does not warn or render a stale portal when unmounted before the open timer fires", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    const { unmount } = renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)

    unmount()

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(screen.queryByRole("link", { name: "Fix preview" })).not.toBeInTheDocument()
    expect(errorSpy).not.toHaveBeenCalled()
    errorSpy.mockRestore()
  })

  it("does not warn or render a stale portal when unmounted before the close timer fires", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    const { unmount } = renderCard()
    const link = screen.getByRole("link", { name: "PR #99" })
    fireEvent.mouseEnter(link)
    await act(async () => {
      vi.runOnlyPendingTimers()
    })
    expect(screen.getByRole("link", { name: "Fix preview" })).toBeInTheDocument()

    fireEvent.mouseLeave(link)
    unmount()

    await act(async () => {
      vi.runOnlyPendingTimers()
    })

    expect(errorSpy).not.toHaveBeenCalled()
    errorSpy.mockRestore()
  })
})
