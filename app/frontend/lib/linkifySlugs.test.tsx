import { fireEvent, render, screen, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { linkifySlugs } from "./linkifySlugs"
import { setSlugReferenceRegistryForTests, type SlugReferenceRegistryEntry } from "./slugReferenceRegistry"

function useTouchPointer() {
  vi.stubGlobal("matchMedia", (query: string) => ({ matches: query.includes("pointer: coarse") }))
}

const registryEntry = (overrides: Partial<SlugReferenceRegistryEntry> & Pick<SlugReferenceRegistryEntry, "prefix" | "type">): SlugReferenceRegistryEntry => ({
  displayLabel: overrides.prefix,
  copyable: true,
  linkable: true,
  previewAvailable: true,
  linkifiesGeneratedText: true,
  hrefTemplate: `/${overrides.type}s/:id`,
  mobileInteractionHints: { tap: "open", long_press: "copy" },
  pluginPreviewComponent: null,
  ...overrides
})

afterEach(() => {
  setSlugReferenceRegistryForTests(null)
  vi.unstubAllGlobals()
})

describe("linkifySlugs", () => {
  it("opens the registered preview with the slug's numeric id", async () => {
    setSlugReferenceRegistryForTests([
      registryEntry({ prefix: "TASK", type: "task", pluginPreviewComponent: ({ id }) => <p>Task preview {id}</p> })
    ])

    const { container } = render(<MemoryRouter>{linkifySlugs("Submit feedback on TASK-42")}</MemoryRouter>)
    expect(container).toHaveTextContent("Submit feedback on TASK-42")
    const link = screen.getByRole("link", { name: "TASK-42" })
    expect(link).toHaveAttribute("href", "/tasks/42")
    fireEvent.focus(link)
    expect(await screen.findByText("Task preview 42")).toBeInTheDocument()
  })

  it("renders registered slug links with hrefs from the registry template", () => {
    setSlugReferenceRegistryForTests([
      registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" }),
      registryEntry({ prefix: "EPIC", type: "epic", hrefTemplate: "/epics/EPIC-:id" }),
      registryEntry({ prefix: "DOC", type: "design_doc", hrefTemplate: "/design_docs/:id" }),
      registryEntry({ prefix: "INSIGHT", type: "insight", hrefTemplate: "/s/INSIGHT-:id" })
    ])

    render(<MemoryRouter>{linkifySlugs("See JOB-42, EPIC-7, DOC-9, and INSIGHT-5")}</MemoryRouter>)

    expect(screen.getByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/jobs/JOB-42")
    expect(screen.getByRole("link", { name: "EPIC-7" })).toHaveAttribute("href", "/epics/EPIC-7")
    expect(screen.getByRole("link", { name: "DOC-9" })).toHaveAttribute("href", "/design_docs/9")
    expect(screen.getByRole("link", { name: "INSIGHT-5" })).toHaveAttribute("href", "/s/INSIGHT-5")
  })

  it("uses caller-supplied href fallbacks when optional slug metadata is unavailable", () => {
    setSlugReferenceRegistryForTests([])

    render(<MemoryRouter>{linkifySlugs("See DOC-9", { hrefFallbacks: { DOC: "/design_docs/:id" } })}</MemoryRouter>)

    expect(screen.getByRole("link", { name: "DOC-9" })).toHaveAttribute("href", "/design_docs/9")
  })

  it("keeps one polished control for registered refs that are both linked and copyable", () => {
    setSlugReferenceRegistryForTests([registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" })])

    render(<MemoryRouter>{linkifySlugs("See JOB-42")}</MemoryRouter>)

    expect(screen.getByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/jobs/JOB-42")
    expect(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" })).toBeInTheDocument()
    expect(screen.getAllByText("JOB-42")).toHaveLength(1)
  })

  it("wraps registered copy-only refs so touch users can open actions", async () => {
    useTouchPointer()
    setSlugReferenceRegistryForTests([registryEntry({ prefix: "INSIGHT", type: "insight", linkable: false, previewAvailable: false, hrefTemplate: null })])

    render(<MemoryRouter>{linkifySlugs("Captured as INSIGHT-5")}</MemoryRouter>)

    expect(screen.getByRole("button", { name: "Copy INSIGHT-5 to clipboard" })).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "INSIGHT-5" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Copy INSIGHT-5 to clipboard" }))
    const actions = await screen.findByRole("dialog", { name: "Actions for INSIGHT-5" })
    expect(within(actions).getByRole("button", { name: "Copy INSIGHT-5" })).toBeInTheDocument()
  })

  it("renders non-copyable registered refs as plain text when they do not linkify generated text", () => {
    setSlugReferenceRegistryForTests([
      registryEntry({
        prefix: "SECRET",
        type: "secret",
        copyable: false,
        linkable: false,
        previewAvailable: false,
        linkifiesGeneratedText: false,
        hrefTemplate: null
      })
    ])

    const { container } = render(<MemoryRouter>{linkifySlugs("Hidden SECRET-1")}</MemoryRouter>)

    expect(container).toHaveTextContent("Hidden SECRET-1")
    expect(screen.queryByRole("button", { name: "Copy SECRET-1 to clipboard" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "SECRET-1" })).not.toBeInTheDocument()
  })

  it("can render registered slugs as copy-only controls without preview cards", () => {
    useTouchPointer()
    setSlugReferenceRegistryForTests([
      registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" }),
      registryEntry({ prefix: "EPIC", type: "epic", hrefTemplate: "/epics/EPIC-:id" })
    ])

    render(<MemoryRouter>{linkifySlugs("Waiting for JOB-42 and EPIC-7", { hoverCards: false, slugStyle: "copyable" })}</MemoryRouter>)

    expect(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy EPIC-7 to clipboard" })).toBeInTheDocument()
    for (const slug of ["JOB-42", "EPIC-7"]) {
      fireEvent.click(screen.getByRole("button", { name: `Copy ${slug} to clipboard` }))
      expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    }
  })

  it("opens actions for registered copyable refs unless hover cards are disabled", async () => {
    useTouchPointer()
    setSlugReferenceRegistryForTests([registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" })])
    const client = new QueryClient({ defaultOptions: { queries: { enabled: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>{linkifySlugs("Waiting for JOB-42", { jobStyle: "copyable" })}</MemoryRouter>
      </QueryClientProvider>
    )

    expect(screen.queryByRole("link", { name: "JOB-42" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" }))
    const actions = await screen.findByRole("dialog", { name: "Actions for JOB-42" })
    expect(within(actions).getByRole("link", { name: "Open JOB-42" })).toHaveAttribute("href", "/jobs/JOB-42")
  })

  it("leaves unregistered uppercase Syrus-style slugs as plain text by default", () => {
    setSlugReferenceRegistryForTests([])

    const { container } = render(<MemoryRouter>{linkifySlugs("Blocked by WF-10")}</MemoryRouter>)

    expect(container).toHaveTextContent("Blocked by WF-10")
    expect(screen.queryByRole("button", { name: "Copy WF-10 to clipboard" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "WF-10" })).not.toBeInTheDocument()
  })

  it("renders unregistered uppercase Syrus-style slugs as copyable text only when requested", () => {
    setSlugReferenceRegistryForTests([])

    render(<MemoryRouter>{linkifySlugs("Blocked by WF-10, WU-22, RUN-33, and STEP-44", { slugStyle: "copyable" })}</MemoryRouter>)

    for (const slug of ["WF-10", "WU-22", "RUN-33", "STEP-44"]) {
      expect(screen.getByRole("button", { name: `Copy ${slug} to clipboard` })).toBeInTheDocument()
      expect(screen.queryByRole("link", { name: slug })).not.toBeInTheDocument()
    }
  })
})
