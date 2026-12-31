import { fireEvent, render, screen, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi } from "vitest"
import { AdminToolCards } from "./AdminToolCards"

describe("AdminToolCards", () => {
  it("renders the heading, filter bar, and an empty state when nothing matches", () => {
    renderRoute("/admin/tool_cards?tool_name=zzz_does_not_exist_zzz")

    expect(screen.getByRole("heading", { name: "Tool Card Catalog" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "+ Add filter" })).toBeInTheDocument()
    expect(screen.getByText("No tools match these filters.")).toBeInTheDocument()
  })

  it("filters the catalog by tool name", () => {
    renderRoute("/admin/tool_cards?tool_name=list_insights")

    expect(screen.getByRole("button", { name: "Tool name contains list_insights" })).toBeInTheDocument()
    expect(screen.getByRole("region", { name: "List insights" })).toBeInTheDocument()
    expect(screen.queryByRole("region", { name: "Bash" })).not.toBeInTheDocument()
    expect(screen.queryByRole("region", { name: "List jobs" })).not.toBeInTheDocument()
  })

  it("matches an entry when owner type, source type, renderer type, and coverage status filters all agree", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash&owner_type=provider&source_type=provider_builtin&renderer_type=generic_fallback&coverage_status=has_examples")

    expect(screen.getByRole("region", { name: "Bash" })).toBeInTheDocument()
  })

  it("excludes an entry once a combined filter field no longer matches it", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash&coverage_status=no_examples")

    expect(screen.queryByRole("region", { name: "Bash" })).not.toBeInTheDocument()
    expect(screen.getByText("No tools match these filters.")).toBeInTheDocument()
  })

  it("keeps a fallback-only, example-less provider tool visible instead of hiding it", () => {
    renderRoute("/admin/tool_cards?tool_name=NotebookEdit")

    const region = screen.getByRole("region", { name: "NotebookEdit" })
    expect(within(region).getByText("provider · claude")).toBeInTheDocument()
    expect(within(region).getByText("Generic fallback")).toBeInTheDocument()
    expect(within(region).getByText("No example fixtures registered for this tool yet.")).toBeInTheDocument()
  })

  it("places a 'Discuss this card' button next to the rendered preview, scoped to the selected example", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash")

    const region = screen.getByRole("region", { name: "Bash" })
    const discussButton = within(region).getByRole("button", { name: "Discuss this card" })
    const preview = within(region).getByLabelText(/Card preview constrained to/)

    // The button and the preview it captures share the same region -- it is
    // scoped to this tool's card, not a page-level action.
    expect(region).toContainElement(discussButton)
    expect(region).toContainElement(preview)
  })

  it("omits the 'Discuss this card' button for an example-less, fallback-only tool", () => {
    renderRoute("/admin/tool_cards?tool_name=NotebookEdit")

    const region = screen.getByRole("region", { name: "NotebookEdit" })
    expect(within(region).queryByRole("button", { name: "Discuss this card" })).not.toBeInTheDocument()
  })

  it("renders a provider built-in's examples and lets an operator switch between them", async () => {
    renderRoute("/admin/tool_cards?tool_name=Bash")

    const region = screen.getByRole("region", { name: "Bash" })
    expect(within(region).getByText("provider_builtin")).toBeInTheDocument()
    fireEvent.click(within(region).getByRole("tab", { name: "Running multiline command" }))
    expect(within(region).getByText("Running")).toBeInTheDocument()
    const preview = within(region).getByTestId("tool-group-preview")
    expect(preview.textContent).toMatch(/^\/bin\/bash -lc .*app spec && sed .*ReviewWorkspace\.tsx'$/)
    expandToolGroup(region)

    fireEvent.click(within(region).getByText(/Raw details/))
    expect(await within(region).findByText(/"command".*\/bin\/bash -lc/)).toBeInTheDocument()

    fireEvent.click(within(region).getByRole("tab", { name: "List the repo root (Codex)" }))
    expect(within(region).getByTestId("tool-group-preview")).toBeEmptyDOMElement()
    expect(within(region).queryByText("Bash(ls -la)")).not.toBeInTheDocument()
  })

  it("renders a plugin-provided card's example through the real chat tool-card path", () => {
    renderRoute("/admin/tool_cards?tool_name=list_insights")

    const region = screen.getByRole("region", { name: "List insights" })
    expect(within(region).getByText("plugin · agent_insights")).toBeInTheDocument()
    expandToolGroup(region)

    expect(within(region).getAllByText("LandingQueueProcessor re-fetches PR mergeability on every poll tick").length).toBeGreaterThan(0)

    fireEvent.click(within(region).getByRole("tab", { name: "No pending insights" }))
    expect(within(region).getByText("No insights match this query.")).toBeInTheDocument()
    expect(within(region).queryAllByText("LandingQueueProcessor re-fetches PR mergeability on every poll tick")).toHaveLength(0)
  })

  it("keeps credential discovery planning identifiers visible through the catalog redaction path", () => {
    renderRoute("/admin/tool_cards?tool_name=credential_store_list_credentials")

    const region = screen.getByRole("region", { name: "Credential store list credentials" })
    expandToolGroup(region)

    expect(within(region).getByText(/credential_store\.url_token/)).toBeInTheDocument()
    expect(within(region).getByText(/credential_store_ssh_exec/)).toBeInTheDocument()
    expect(region).not.toHaveTextContent("[redacted]")
  })

  it("preserves chat context for catalog links into preview-panel workspaces", () => {
    renderRoute("/admin/tool_cards?tool_name=write_preview_file")

    const region = screen.getByRole("region", { name: "Write preview file" })
    expandToolGroup(region)

    expect(within(region).getByRole("link", { name: "Panel #42" })).toHaveAttribute("href", "/chats/8?workspace=preview%3A42")
  })

  it("preserves prior calls used by a plugin card's catalog example", () => {
    renderRoute("/admin/tool_cards?tool_name=mysql_db_browser_list_databases")

    const region = screen.getByRole("region", { name: "Mysql db browser list databases" })
    expandToolGroup(region)

    expect(within(region).getByRole("link", { name: "Production reporting (#7)" })).toHaveAttribute("href", "/db_browser?connection_id=7")
    expect(within(region).queryByRole("link", { name: "Connection #7" })).not.toBeInTheDocument()
  })

  it("renders a core mcp_tool card with multiple examples, including a malformed-payload fallback", () => {
    renderRoute("/admin/tool_cards?tool_name=list_jobs")

    const region = screen.getByRole("region", { name: "List jobs" })
    expandToolGroup(region)

    expect(within(region).getAllByText("JOB-101").length).toBeGreaterThan(0)
    expect(within(region).getAllByText("JOB-102").length).toBeGreaterThan(0)

    fireEvent.click(within(region).getByRole("tab", { name: "Malformed: missing jobs key" }))
    expect(within(region).queryByText("JOB-101")).not.toBeInTheDocument()
  })

  it("renders the terminal screenshot artifact fixture through the real card path", () => {
    renderRoute("/admin/tool_cards?tool_name=runtime_capture_artifact")

    const region = screen.getByRole("region", { name: "Runtime capture artifact" })
    expect(within(region).queryByText("No example fixtures registered for this tool yet.")).not.toBeInTheDocument()
    expandToolGroup(region)

    expect(within(region).getByRole("img", { name: "Terminal screenshot" })).toHaveAttribute("src", expect.stringMatching(/^data:image\/png;base64,/))
    expect(within(region).getByRole("link", { name: "/api/v1/app/chats/12/runtime_sessions/23/frame" })).toBeInTheDocument()
  })

  it("passes catalog presentation data through to chat feedback media and pending-action links", () => {
    renderRoute("/admin/tool_cards?tool_name=submit_chat_feedback")

    const region = screen.getByRole("region", { name: "Submit chat feedback" })
    expandToolGroup(region)

    expect(within(region).getByRole("img", { name: "Mobile header" })).toHaveAttribute("src", expect.stringMatching(/^data:image\/svg\+xml/))
    expect(within(region).getByRole("button", { name: "Open Header hierarchy" })).toBeInTheDocument()
    expect(within(region).getByRole("link", { name: "Pending action #501" })).toHaveAttribute("href", "/chats/12#pending-action-501")
    expect(within(region).getByText("artifact:unresolved-reference")).toBeInTheDocument()
  })

  it("preserves prior tool results used by a catalog example", () => {
    renderRoute("/admin/tool_cards?tool_name=add_job_tag")

    const region = screen.getByRole("region", { name: "Add job tag" })
    expect(within(region).getByText(/^Added area:ui · JOB-7/)).toBeInTheDocument()
    expect(within(region).queryByText(/^Added tag #10 · JOB-7/)).not.toBeInTheDocument()
    expandToolGroup(region)

    expect(within(region).getAllByText("area:ui").length).toBeGreaterThan(0)
    expect(within(region).queryByText("Tag #10")).not.toBeInTheDocument()
    expect(within(region).getByRole("link", { name: "JOB-7" })).toHaveAttribute("href", "/jobs/7")
    expect(within(region).getByText((_, element) => /^area:ui\s*#10$/.test(element?.textContent ?? ""))).toHaveStyle({
      backgroundColor: "#dbeafe",
      color: "#1d4ed8"
    })
  })

  it("preserves prior calls used for changed-field comparisons", () => {
    renderRoute("/admin/tool_cards?tool_name=update_scheduled_task")

    const region = screen.getByRole("region", { name: "Update scheduled task" })
    expandToolGroup(region)

    expect(within(region).getByText("Nightly health check → Weekday health check")).toBeInTheDocument()
    expect(within(region).getByText("Previous prompt")).toBeInTheDocument()
    expect(within(region).getByText("Check main.")).toBeInTheDocument()
    expect(within(region).getByText("Updated prompt")).toBeInTheDocument()
  })

  it("preserves pending state when switching from a settled empty result", () => {
    renderRoute("/admin/tool_cards?tool_name=remove_job_tag&tool=remove_job_tag&example=empty_result")

    const region = screen.getByRole("region", { name: "Remove job tag" })
    expect(within(region).getByText("Done")).toBeInTheDocument()
    expect(within(region).getByText(/Remove tag #10 returned an unexpected response/)).toBeInTheDocument()

    fireEvent.click(within(region).getByRole("tab", { name: "Pending result" }))

    expect(within(region).getByText("Running")).toBeInTheDocument()
    expect(within(region).getByText(/Removing tag #10 · JOB-7/)).toBeInTheDocument()
    expect(within(region).queryByText(/returned an unexpected response/)).not.toBeInTheDocument()

    expandToolGroup(region)
    expect(within(region).getByText("pending")).toBeInTheDocument()
  })

  it("renders add_job_dependency examples and links across desktop and phone previews", () => {
    renderRoute("/admin/tool_cards?tool_name=add_job_dependency")

    const region = screen.getByRole("region", { name: "Add job dependency" })
    expect(within(region).queryByText("No example fixtures registered for this tool yet.")).not.toBeInTheDocument()
    expandToolGroup(region)

    const dependencies = within(region).getByText("Current dependencies")
    const links = within(region).getAllByRole("link", { name: "JOB-49" })
    // Link both the requested change and the resulting list of dependencies.
    expect(links.some((link) => link.compareDocumentPosition(dependencies) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true)
    expect(links.some((link) => link.compareDocumentPosition(dependencies) & Node.DOCUMENT_POSITION_PRECEDING)).toBe(true)
    for (const link of links) {
      expect(link).toHaveAttribute("href", "/jobs/49")
    }
    expect(within(region).getByRole("link", { name: "EPIC-12" })).toHaveAttribute("href", "/epics/12")
    expect(within(region).getByText("· success")).toBeInTheDocument()
    expect(within(region).getByText("· stage production")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("tab", { name: "Phone (390px)" }))
    expect(within(region).getByRole("link", { name: "EPIC-12" })).toHaveAttribute("href", "/epics/12")

    fireEvent.click(within(region).getByRole("tab", { name: "Validation error" }))
    expect(within(region).getByText("Error: Job cannot depend on itself")).toBeInTheDocument()

    fireEvent.click(within(region).getByRole("tab", { name: "No current dependencies" }))
    const preview = within(region).getByLabelText(/Card preview constrained to/)
    expect(within(preview).getByText("No current dependencies")).toBeInTheDocument()
  })

  it("renders live pending-action detail and state for catalog fixtures", () => {
    renderRoute("/admin/tool_cards?tool_name=force_landing_recheck")

    const region = screen.getByRole("region", { name: "Force landing recheck" })
    expandToolGroup(region)

    expect(within(region).getByText(/observed blocker: dependencies/)).toBeInTheDocument()

    fireEvent.click(within(region).getByRole("tab", { name: "Bulk confirmed with refreshed outcome" }))

    expect(within(region).getByText("confirmed")).toBeInTheDocument()
    expect(within(region).getByText("Landing recheck outcome")).toBeInTheDocument()
    expect(within(region).getByText(/refreshed state: closed/)).toBeInTheDocument()
  })

  it("refreshes a pending-action card's collapsed summary from its live catalog state", () => {
    renderRoute("/admin/tool_cards?tool_name=pause_landing_queue")

    const region = screen.getByRole("region", { name: "Pause landing queue" })
    expect(within(region).getByText("Pause landing queue · Pending")).toBeInTheDocument()

    fireEvent.click(within(region).getByRole("tab", { name: "Landing queue paused" }))
    expect(within(region).getByText("Pause landing queue · Paused")).toBeInTheDocument()
    expect(within(region).queryByText("Pause landing queue · Pending")).not.toBeInTheDocument()

    fireEvent.click(within(region).getByRole("tab", { name: "Queue pause rejected" }))
    expect(within(region).getByText("Pause landing queue · Rejected")).toBeInTheDocument()
    expect(within(region).queryByText("Pause landing queue · Pending")).not.toBeInTheDocument()
  })

  it("renders a confirmed feedback poll's live outcome across desktop and phone previews", () => {
    renderRoute("/admin/tool_cards?tool_name=poll_job_feedback")

    const region = screen.getByRole("region", { name: "Poll job feedback" })
    fireEvent.click(within(region).getByRole("tab", { name: "Confirmed feedback poll with PR outcome" }))

    expect(within(region).getByText(/Feedback poll queued · JOB-46/)).toBeInTheDocument()
    expandToolGroup(region)
    expect(within(region).getByRole("link", { name: "PR #321" })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/321")
    expect(within(region).getByText("succeeded")).toBeInTheDocument()
    expect(within(region).getByText("Queueing PR feedback poll...")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("tab", { name: "Phone (390px)" }))
    expect(within(region).getByRole("link", { name: "PR #321" })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/321")
    expect(within(region).getByText("succeeded")).toBeInTheDocument()
  })

  it("deep-links directly to a specific tool and example", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash&tool=Bash&example=command_failed")

    const region = screen.getByRole("region", { name: "Bash" })
    expect(within(region).getByRole("tab", { name: "Error: command failed", selected: true })).toBeInTheDocument()
  })

  it("defaults the preview viewport to desktop and lets an operator switch presets", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash")

    const switcher = screen.getByRole("tablist", { name: "Preview viewport" })
    expect(within(switcher).getByRole("tab", { name: "Desktop (1280px)", selected: true })).toBeInTheDocument()

    const region = screen.getByRole("region", { name: "Bash" })
    expandToolGroup(region)
    expect(within(region).getByTitle("Bash")).toHaveTextContent("Bash")
    expect(within(region).queryByText("Bash(ls)")).not.toBeInTheDocument()

    fireEvent.click(within(switcher).getByRole("tab", { name: "Phone (390px)" }))

    expect(within(switcher).getByRole("tab", { name: "Phone (390px)", selected: true })).toBeInTheDocument()
    expect(within(region).getByTitle("Bash")).toHaveTextContent("Bash")
    expect(within(region).queryByText("Bash(ls)")).not.toBeInTheDocument()
  })

  it("switches the default preview to phone when the browser is resized to a phone width", ({ onTestFinished }) => {
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    vi.stubGlobal("innerWidth", 1280)
    renderRoute("/admin/tool_cards?tool_name=Bash")

    const switcher = screen.getByRole("tablist", { name: "Preview viewport" })
    expect(within(switcher).getByRole("tab", { name: "Desktop (1280px)", selected: true })).toBeInTheDocument()

    vi.stubGlobal("innerWidth", 390)
    fireEvent(window, new Event("resize"))

    expect(within(switcher).getByRole("tab", { name: "Phone (390px)", selected: true })).toBeInTheDocument()
    expect(within(screen.getByRole("region", { name: "Bash" })).getByLabelText(/Card preview constrained to/).style.width).toBe("390px")
  })

  it("applies each preset's width as an explicit inline width, not a max-width, on the preview frame", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash")

    const region = screen.getByRole("region", { name: "Bash" })
    const frame = () => within(region).getByLabelText(/Card preview constrained to/)

    // Explicit `width` (not `max-width`) is required so a preset wider than
    // the ambient page content -- e.g. "wide desktop" at 1600px under the
    // page's max-w-[96rem]/1536px cap -- still applies its full requested
    // width and overflows into a scrollbar, instead of silently collapsing
    // to whatever width the surrounding container happens to have.
    expect(frame().style.width).toBe("1280px")
    expect(frame().style.maxWidth).toBe("")

    fireEvent.click(screen.getByRole("tab", { name: "Wide desktop (1600px)" }))
    expect(frame().style.width).toBe("1600px")
    expect(frame().style.maxWidth).toBe("")

    fireEvent.click(screen.getByRole("tab", { name: "Phone (390px)" }))
    expect(frame().style.width).toBe("390px")
  })

  it("reads the initial viewport preset from the URL and keeps it in the deep-link query params", () => {
    renderRoute("/admin/tool_cards?tool_name=Bash&viewport=wide")

    const switcher = screen.getByRole("tablist", { name: "Preview viewport" })
    expect(within(switcher).getByRole("tab", { name: "Wide desktop (1600px)", selected: true })).toBeInTheDocument()

    const wideTab = within(switcher).getByRole("tab", { name: "Wide desktop (1600px)" })
    expect(wideTab).toHaveAttribute("href", expect.stringContaining("viewport=wide"))

    const phoneTab = within(switcher).getByRole("tab", { name: "Phone (390px)" })
    expect(phoneTab).toHaveAttribute("href", expect.stringContaining("tool_name=Bash"))
  })
})

function renderRoute(initialEntry = "/admin/tool_cards") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route element={<AdminToolCards />} path="/admin/tool_cards" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function expandToolGroup(region: HTMLElement) {
  const preview = within(region).getByLabelText(/Card preview constrained to/)
  fireEvent.click(within(preview).getByTestId("collapsed-tool-group-header"))
}
