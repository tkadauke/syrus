import { act, fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { WorkflowReference } from "./WorkflowReference"

function mockPointer(fine: boolean) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches: query.includes("(hover: hover) and (pointer: fine)") ? fine : query.includes("(hover: none) and (pointer: coarse)") ? !fine : false,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn()
    }))
  })
}

function renderReference() {
  const client = new QueryClient({ defaultOptions: { queries: { gcTime: Infinity } } })
  const path = "/app-shell/jobs/7?tab=workflows#workflow-42"
  client.setQueryData(["workflow-preview", 42], {
    workflow: { id: 42, slug: "WF-42", path, trigger_label: "Initial implementation", state: "running", steps: [] }
  })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <WorkflowReference path={path} slug="WF-42" />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("WorkflowReference", () => {
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("opens the workflow preview on desktop hover and focus", async () => {
    vi.useFakeTimers()
    mockPointer(true)
    renderReference()
    const link = screen.getByRole("link", { name: "WF-42" })

    fireEvent.mouseEnter(link)
    await act(async () => vi.runOnlyPendingTimers())
    expect(screen.getByRole("link", { name: "WF-42 Initial implementation" })).toHaveTextContent("Initial implementation")

    fireEvent.mouseLeave(link)
    await act(async () => vi.runOnlyPendingTimers())
    expect(screen.queryByText("Initial implementation")).not.toBeInTheDocument()
    fireEvent.focus(link)
    expect(screen.getByRole("link", { name: "WF-42 Initial implementation" })).toBeInTheDocument()
  })

  it("opens touch actions with the caller-provided destination", () => {
    mockPointer(false)
    renderReference()

    fireEvent.click(screen.getByRole("link", { name: "WF-42" }))

    expect(screen.getByRole("dialog", { name: "Actions for WF-42" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open WF-42" })).toHaveAttribute("href", "/app-shell/jobs/7?tab=workflows#workflow-42")
    expect(screen.getByRole("button", { name: "Copy WF-42" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "WF-42 Initial implementation" })).toBeInTheDocument()
  })
})
