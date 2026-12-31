import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter } from "react-router-dom"
import { jsonResponse } from "../testSupport"
import { PermissionsSettingsRoute } from "./PermissionsSettings"

describe("PermissionsSettingsRoute", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows loading progress and responds to mode changes before permissions arrive", async () => {
    let resolvePermissions!: () => void
    const permissionsResponse = new Promise<void>((resolve) => {
      resolvePermissions = resolve
    })
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      if (String(input).endsWith("/permission_hub_preferences")) return Promise.resolve(jsonResponse({ mode: "advanced" }))
      await permissionsResponse
      return jsonResponse(payload())
    })
    renderRoute()

    expect(screen.getByRole("status")).toHaveTextContent("Loading permissions…")
    expect(screen.getByRole("status").querySelector(".animate-spin")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Advanced" }))
    expect(screen.getByRole("button", { name: "Advanced", pressed: true })).toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Permission views" })).not.toBeInTheDocument()

    resolvePermissions()
    expect(await screen.findByRole("navigation", { name: "Permission views" })).toBeInTheDocument()
    expect(screen.queryByRole("status")).not.toBeInTheDocument()
  })

  it("defaults a new operator to Simple with only the permission profile", async () => {
    const data = payload()
    data.permission_hub_mode = "simple"
    vi.spyOn(globalThis, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(data)))
    renderRoute()

    expect(await screen.findByRole("button", { name: "Simple", pressed: true })).toBeInTheDocument()
    expect(await screen.findByRole("heading", { name: "Choose a permission profile" })).toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Permission views" })).not.toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Inherited policy" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Open approval inbox" })).not.toBeInTheDocument()
  })

  it("persists Advanced and exposes stable deep links for its views", async () => {
    const data = payload()
    data.permission_hub_mode = "simple"
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path.endsWith("/permission_hub_preferences") && init?.method === "PATCH") return Promise.resolve(jsonResponse({ mode: "advanced" }))
      if (path.endsWith("/history")) return Promise.resolve(jsonResponse(historyPayload()))
      return Promise.resolve(jsonResponse(data))
    })
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Advanced" }))
    expect(await screen.findByRole("navigation", { name: "Permission views" })).toBeInTheDocument()
    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/permission_hub_preferences",
        expect.objectContaining({ method: "PATCH", body: JSON.stringify({ permission_hub_preferences: { mode: "advanced" } }) })
      )
    )
    fireEvent.click(screen.getByRole("button", { name: "History" }))
    expect(screen.getByRole("button", { name: "History" })).toHaveClass("border-brand")
  })

  it("opens Advanced for a linked view even when the stored preference is Simple", async () => {
    const data = payload()
    data.permission_hub_mode = "simple"
    vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path.endsWith("/history")) return Promise.resolve(jsonResponse(historyPayload()))
      return Promise.resolve(jsonResponse(data))
    })
    renderRoute("/settings/permissions?view=history")

    expect(await screen.findByRole("button", { name: "Advanced", pressed: true })).toBeInTheDocument()
    expect(await screen.findByText("Authorization request")).toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Inherited policy" })).not.toBeInTheDocument()
  })

  it("shows every authority subject in the resource view", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(payload())))
    renderRoute("/settings/permissions?view=resources")

    expect(await screen.findByRole("heading", { name: "Resource access" })).toBeInTheDocument()
    expect(await screen.findByText("Interactive chat")).toBeInTheDocument()
  })

  it("renders the shared history filter bar and requests the next server page", async () => {
    const history = historyPayload()
    history.history_pagination = { page: 1, per_page: 25, total: 26, total_pages: 2, has_more: true }
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
      if (String(input).includes("/history")) return Promise.resolve(jsonResponse(history))
      return Promise.resolve(jsonResponse(payload()))
    })
    renderRoute("/settings/permissions?view=history")

    expect(await screen.findByRole("button", { name: /Add filter/ })).toBeInTheDocument()
    expect(screen.getByText("Showing 1–25 of 26")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("link", { name: "Next" }))

    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/permission_rules/history?page=2", expect.objectContaining({ credentials: "same-origin" }))
    )
  })

  it("contains wide permission content in local horizontal scrollers", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
      if (String(input).endsWith("/history")) return Promise.resolve(jsonResponse(historyPayload()))
      return Promise.resolve(jsonResponse(payload()))
    })
    const { container } = renderRoute()

    const hub = await screen.findByRole("main", { name: "Permissions" })
    expect(hub).toHaveClass("min-w-0", "px-4", "sm:px-6")
    const tabs = await screen.findByRole("navigation", { name: "Permission views" })
    expect(tabs).toHaveClass("min-w-0", "overflow-x-auto")
    expect(within(tabs).getByRole("button", { name: "AI approvals" })).toHaveClass("shrink-0")
    expect(container.querySelector('[data-data-table-overflow-wrapper="true"]')).toHaveClass("max-w-full", "overflow-x-auto")

    fireEvent.click(screen.getByRole("button", { name: "Rules" }))
    expect(container.querySelector("#permission-rule-4")).toHaveClass("min-w-0", "overflow-x-auto")
    fireEvent.click(screen.getByRole("button", { name: "New rule" }))
    expect(await screen.findByTestId("permission-rule-editor")).toHaveClass("min-w-0", "overflow-x-auto")

    fireEvent.click(screen.getByRole("button", { name: "History" }))
    expect((await screen.findByText("Authorization request")).closest("li")).toHaveClass("min-w-0", "overflow-x-auto")
  })

  it("separates editable user rules from inherited read-only policy", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(payload())))
    renderRoute()

    const inherited = (await screen.findByRole("heading", { name: "Inherited policy" })).closest("section")!
    expect(within(inherited).getAllByText("Read only")).toHaveLength(payload().inherited.length)
    expect(within(inherited).getAllByText(/are decisive/)).toHaveLength(payload().inherited.length)
    expect(within(inherited).getByText(/Syrus Jobs — Cancel Job/)).toBeInTheDocument()
    expect(within(inherited).getByText(/Permits an agent to cancel a job/)).toBeInTheDocument()

    fireEvent.click(await screen.findByRole("button", { name: "Rules" }))
    expect((await screen.findAllByText("syrus.jobs@v1 · cancel@v1")).length).toBeGreaterThanOrEqual(1)
    expect(screen.getByRole("button", { name: "Revoke" })).toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Inherited policy" })).not.toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open approval inbox" })).toHaveAttribute("href", "/permissions/inbox")
  })

  it("previews and applies a fast permission profile for the selected chat surface", async () => {
    const data = payload()
    data.permission_hub_mode = "simple"
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
      if (String(input).endsWith("/preview_profile"))
        return Promise.resolve(
          jsonResponse({
            preview: {
              profile: { key: "full_access@v1", label: "Full access", description: "Allow eligible capabilities." },
              subject_selector_type: "interactive_chat",
              revoked: payload().rules,
              replacements: [
                { policy: "allow", capability: "syrus.jobs@v1", operation: "cancel@v1", resource_scope_label: "All resources" },
                {
                  policy: "ask",
                  capability: "attach_repository@v1",
                  operation: "attach_repository/attach_repository@v1",
                  resource_scope_label: "All resources"
                }
              ]
            },
            confirmation_digest: "profile-digest"
          })
        )
      if (String(input).endsWith("/apply_profile")) return Promise.resolve(jsonResponse({ rules: [], profile: "full_access@v1" }))
      return Promise.resolve(jsonResponse(data))
    })
    renderRoute()

    const fullAccess = (await screen.findByRole("heading", { name: "Full access" })).closest("article")!
    fireEvent.click(within(fullAccess).getByRole("button", { name: "Select" }))
    const dialog = await screen.findByRole("dialog", { name: "Change permission profile" })
    expect(dialog).toHaveClass("min-w-0", "overflow-x-hidden")
    expect(dialog).toHaveTextContent("Apply Full access to Interactive chat")
    expect(dialog).toHaveTextContent("Rules removed (1)")
    expect(dialog).toHaveTextContent("Profile rules added (2)")
    expect(dialog).toHaveTextContent("Allow · Syrus Jobs — Cancel Job")
    expect(dialog).toHaveTextContent("syrus.jobs@v1 · cancel@v1")
    expect(dialog).toHaveTextContent("safety ceilings")
    fireEvent.click(screen.getByRole("button", { name: "Apply profile" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/permission_rules/apply_profile", expect.objectContaining({ method: "POST" })))
    const call = fetchSpy.mock.calls.find(([path]) => String(path).endsWith("/apply_profile"))!
    expect(JSON.parse(String(call[1]?.body))).toEqual({
      profile: "full_access@v1",
      subject_selector_type: "interactive_chat",
      confirmation_digest: "profile-digest"
    })
  })

  it("creates a rule through the shared editor's preview and apply contract", async () => {
    const fetchSpy = mockHub()
    renderRoute()
    fireEvent.click(await screen.findByRole("button", { name: "Rules" }))
    fireEvent.click(await screen.findByRole("button", { name: "New rule" }))
    fireEvent.change(await screen.findByLabelText("Capability"), { target: { value: "syrus.jobs@v1|cancel@v1" } })
    fireEvent.change(await screen.findByLabelText("Applies to"), { target: { value: "interactive_chat" } })
    fireEvent.click(screen.getByRole("button", { name: "Review rule" }))
    expect(await screen.findByText("Effective rule")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Save rule" }))

    await waitFor(() => expect(screen.getByText("Rule saved")).toBeInTheDocument())
    const apply = fetchSpy.mock.calls.find(([path]) => String(path).endsWith("/permission_rule_drafts/apply"))!
    expect(JSON.parse(String(apply[1]?.body))).toMatchObject({
      digest: "hub-digest",
      draft: { policy: "allow", subject_selector_type: "interactive_chat", capability: "syrus.jobs@v1", operation: "cancel@v1" }
    })
  })

  it("edits an existing rule by replacing it through the editor", async () => {
    const fetchSpy = mockHub()
    renderRoute()
    fireEvent.click(await screen.findByRole("button", { name: "Rules" }))
    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    expect(await screen.findByRole("heading", { name: "Edit permission rule" })).toBeInTheDocument()
    await screen.findByLabelText("Applies to")
    fireEvent.click(screen.getByRole("button", { name: "Review rule" }))
    fireEvent.click(await screen.findByRole("button", { name: "Save rule" }))

    await waitFor(() => expect(screen.getByText("Rule saved")).toBeInTheDocument())
    const apply = fetchSpy.mock.calls.find(([path]) => String(path).endsWith("/permission_rule_drafts/apply"))!
    expect(JSON.parse(String(apply[1]?.body))).toMatchObject({ replace_rule_id: 4 })
  })

  it("never saves one rule's fields while replacing another when Edit is clicked on a second rule", async () => {
    const fetchSpy = mockHub()
    const data = payload()
    Object.assign(data.rules[0], { rationale: "first rule" })
    data.rules.push({ ...data.rules[0], id: 5, rationale: "second" } as unknown as (typeof data.rules)[number])
    fetchSpy.mockImplementation((input) => {
      const path = String(input)
      if (path.includes("/permission_rule_drafts/options")) return Promise.resolve(jsonResponse({ options: hubOptions }))
      if (path.endsWith("/permission_rule_drafts/preview")) return Promise.resolve(jsonResponse({ preview: hubPreview }))
      if (path.endsWith("/permission_rule_drafts/apply"))
        return Promise.resolve(
          jsonResponse(
            {
              authority: { kind: "PermissionRule", id: 9, capability: "syrus.jobs@v1", operation: "cancel@v1" },
              permissions: data
            },
            201
          )
        )
      return Promise.resolve(jsonResponse(data))
    })
    renderRoute()
    fireEvent.click(await screen.findByRole("button", { name: "Rules" }))
    const first = (await screen.findByText(/· first rule/)).closest("article")!
    fireEvent.click(within(first).getByRole("button", { name: "Edit" }))
    fireEvent.change(await screen.findByLabelText("Rationale (optional)"), { target: { value: "typed for rule 4" } })
    const second = screen.getByText(/· second/).closest("article")!
    fireEvent.click(within(second).getByRole("button", { name: "Edit" }))

    expect(await screen.findByLabelText("Rationale (optional)")).toHaveValue("second")
    await screen.findByLabelText("Applies to")
    fireEvent.click(screen.getByRole("button", { name: "Review rule" }))
    fireEvent.click(await screen.findByRole("button", { name: "Save rule" }))
    await waitFor(() => expect(screen.getByText("Rule saved")).toBeInTheDocument())
    const apply = fetchSpy.mock.calls.find(([path]) => String(path).endsWith("/permission_rule_drafts/apply"))!
    expect(JSON.parse(String(apply[1]?.body))).toMatchObject({ replace_rule_id: 5, draft: { rationale: "second" } })
  })

  it("opens the editor prefilled from a card's deep link", async () => {
    const fetchSpy = mockHub()
    renderRoute("/settings/permissions?request=7&item=9")

    expect(await screen.findByRole("heading", { name: "Customize permission rule" })).toBeInTheDocument()
    const call = fetchSpy.mock.calls.find(([path]) => String(path).endsWith("/permission_rule_drafts/from_request"))!
    expect(JSON.parse(String(call[1]?.body))).toMatchObject({ request_id: 7, item_id: 9 })
  })

  it("highlights the rule a card links to", async () => {
    mockHub()
    renderRoute("/settings/permissions?rule=4")

    const rule = await screen.findByRole("article", { current: true })
    expect(rule).toHaveAttribute("id", "permission-rule-4")
  })

  it("shows a failed revoke instead of silently leaving the rule active", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation((input) =>
      Promise.resolve(
        String(input).endsWith("/revoke")
          ? jsonResponse({ error: { code: "invalid_permission_rule", message: "rule could not be revoked" } }, 422)
          : jsonResponse(payload())
      )
    )
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Rules" }))

    fireEvent.click(await screen.findByRole("button", { name: "Revoke" }))

    expect(await screen.findByText("rule could not be revoked")).toBeInTheDocument()
  })

  it("previews every selected matrix grant before applying it", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path.endsWith("/preview_bulk"))
        return Promise.resolve(
          jsonResponse({
            preview: [
              {
                action: "grant",
                policy: "allow",
                subject: "interactive_chat",
                capability: "syrus.jobs@v1",
                operation: "cancel@v1",
                resource_scope_label: "All resources"
              }
            ],
            confirmation_digest: "signed-preview"
          })
        )
      if (path.endsWith("/bulk")) return Promise.resolve(jsonResponse({ rules: [] }))
      return Promise.resolve(jsonResponse(payload()))
    })
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: /Syrus Jobs/ }))
    fireEvent.click(await screen.findByRole("checkbox", { name: "Select syrus.jobs@v1 cancel@v1" }))
    fireEvent.click(screen.getByRole("button", { name: "Allow selected (1)" }))
    const dialog = await screen.findByRole("dialog", { name: "Confirm permission changes" })
    expect(dialog).toHaveTextContent("Syrus Jobs — Cancel Job")
    expect(dialog).toHaveTextContent("syrus.jobs@v1 · cancel@v1")
    fireEvent.click(screen.getByRole("button", { name: "Confirm changes" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/permission_rules/bulk", expect.objectContaining({ method: "POST" })))
    const call = fetchSpy.mock.calls.find(([path]) => path === "/api/v1/app/permission_rules/bulk")!
    expect(JSON.parse(String(call[1]?.body))).toMatchObject({ confirmation_digest: "signed-preview" })
  })

  it("shows when an effective matrix state varies by resource", async () => {
    const response = payload()
    response.inherited[0].matrix_states.interactive_chat = "scoped"
    vi.spyOn(globalThis, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(response)))

    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: /Attach Repository/ }))
    expect((await screen.findAllByText("Varies by resource")).length).toBeGreaterThanOrEqual(2)
  })

  it("groups operations by capability, keeps policy summaries visible, and expands on demand", async () => {
    const response = payload()
    response.inherited.push({
      ...response.inherited[1],
      operation: "retry@v1",
      presentation: {
        ...response.inherited[1].presentation,
        operation_name: "Retry Job",
        operation_description: "Permits an agent to retry a job."
      },
      matrix_states: { interactive_chat: "allow", coding_chat: "deny", local_chat: "deny" }
    })
    vi.spyOn(globalThis, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(response)))
    renderRoute()

    const group = await screen.findByRole("button", { name: /Syrus Jobs/ })
    expect(group).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByRole("checkbox", { name: "Select syrus.jobs@v1 cancel@v1" })).not.toBeInTheDocument()
    expect(group).toHaveTextContent("2 operations")
    expect(screen.getAllByText("Allow").length).toBeGreaterThan(0)
    expect(screen.getAllByText("Ask").length).toBeGreaterThan(0)

    fireEvent.click(group)
    expect(group).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByRole("checkbox", { name: "Select syrus.jobs@v1 cancel@v1" })).toBeInTheDocument()
    expect(screen.getByRole("checkbox", { name: "Select syrus.jobs@v1 retry@v1" })).toBeInTheDocument()
  })

  it("expands the containing capability for search results and operation deep links", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(payload())))
    const { unmount } = renderRoute()

    fireEvent.change(await screen.findByRole("searchbox", { name: "Search capabilities and operations" }), { target: { value: "Cancel Job" } })
    expect(screen.getByRole("checkbox", { name: "Select syrus.jobs@v1 cancel@v1" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Attach Repository.*1 operation/ })).not.toBeInTheDocument()

    unmount()
    renderRoute("/settings/permissions?capability=syrus.jobs%40v1&operation=cancel%40v1")
    expect(await screen.findByRole("button", { name: /Syrus Jobs/ })).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByRole("checkbox", { name: "Select syrus.jobs@v1 cancel@v1" }).closest("tr")).toHaveAttribute("aria-current", "true")
  })

  it("shows active lease lifecycle and redacted authorization history", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
      if (String(input).endsWith("/history")) {
        return Promise.resolve(jsonResponse(historyPayload()))
      }
      return Promise.resolve(jsonResponse(payload()))
    })
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Active leases" }))
    expect(await screen.findByRole("heading", { name: "Active permission leases" })).toBeInTheDocument()
    expect(await screen.findByText("1 / 3")).toBeInTheDocument()
    expect(screen.getByText("Fix stuck job")).toBeInTheDocument()
    expect(screen.getAllByText(/syrus\.jobs@v1 · cancel@v1/).length).toBeGreaterThan(0)

    fireEvent.click(screen.getByRole("button", { name: "History" }))
    expect(await screen.findByText("Authorization request")).toBeInTheDocument()
    expect(screen.getAllByText("Syrus Jobs — Cancel Job").length).toBeGreaterThan(0)
    expect(screen.getAllByText(/syrus\.jobs@v1 · cancel@v1/).length).toBeGreaterThan(0)
    expect(screen.getByText("Repeated requests were escalated into this decision.")).toBeInTheDocument()
    expect(screen.getByText(/\[redacted\]/)).toBeInTheDocument()
  })
  it("shows the AI approval section disabled until a provider exists and revokes delegations immediately", async () => {
    const permissionsPayload = payload()
    permissionsPayload.inherited.push({
      ...permissionsPayload.inherited[0],
      capability: "syrus.permissions@v1",
      operation: "syrus.permissions/list_permissions@v1",
      presentation: {
        capability_name: "Syrus Permissions",
        capability_description: "Permits access to permission management.",
        operation_name: "List Permissions",
        operation_description: "Permits an agent to list permissions."
      }
    })
    const empty = {
      enabled: false,
      can_manage_plugins: false,
      plugins: [
        {
          name: "visible_example",
          display_name: "Visible Example",
          installed: true,
          capabilities: [{ identifier: "example.read@v1", name: "Read examples" }],
          tools: ["read_example"]
        }
      ],
      providers: [],
      delegations: [],
      human_only: { effects: ["financial"], capabilities: [] },
      history: []
    }
    const enabled = {
      enabled: true,
      can_manage_plugins: true,
      plugins: [
        {
          name: "installed_example",
          display_name: "Installed Example",
          installed: true,
          capabilities: [{ identifier: "example.read@v1", name: "Read examples" }],
          tools: ["read_example"]
        },
        {
          name: "available_example",
          display_name: "Available Example",
          installed: false,
          capabilities: [{ identifier: "example.write@v1", name: "Write examples" }],
          tools: ["write_example"]
        }
      ],
      providers: [{ provider_key: "reviewer", display_name: "Reviewer", data_sharing: "Sent to Reviewer Cloud", default_guidance: "Be careful" }],
      delegations: [
        {
          id: 9,
          provider_key: "reviewer",
          provider_name: "Reviewer",
          capability: "syrus.jobs@v1",
          resource_type: "job",
          resource_scope: { job_id: 1 },
          excluded_effects: ["financial"],
          status: "active",
          revoked_at: null,
          created_at: "2026-01-01T00:00:00Z"
        }
      ],
      human_only: { effects: ["financial"], capabilities: ["syrus.permissions"] },
      history: [
        {
          id: 1,
          occurred_at: "2026-01-01T00:00:00Z",
          request_id: 3,
          purpose: "Cancel job",
          outcome: "allow",
          provider_outcome: null,
          rationale: "Safe",
          delegation_id: 9
        }
      ]
    }
    let current: unknown = empty
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url.endsWith("/approval_delegations/9/revoke")) {
        current = { ...enabled, delegations: [{ ...enabled.delegations[0], status: "revoked" }] }
        return Promise.resolve(jsonResponse({}))
      }
      return Promise.resolve(jsonResponse(url.endsWith("/approval_delegations") ? current : permissionsPayload))
    })
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "AI approvals" }))
    const disabledNotice = await screen.findByText(/AI approvals are off/)
    expect(disabledNotice.closest("section")).toHaveClass("min-w-0", "p-4", "sm:p-5")
    expect(screen.getByRole("region", { name: "Installed plugins" })).toHaveTextContent("Visible Example")
    expect(screen.queryByRole("link", { name: "Manage plugins" })).not.toBeInTheDocument()

    current = enabled
    fireEvent.click(screen.getByRole("button", { name: "Agent matrix" }))
    fireEvent.click(screen.getByRole("button", { name: "AI approvals" }))
    expect(await screen.findByText(/Sent to Reviewer Cloud/)).toBeInTheDocument()
    expect(screen.getByText(/Always decided by a human.*Syrus Permissions/)).toBeInTheDocument()
    expect(screen.getByText("syrus.permissions")).toBeInTheDocument()
    expect(screen.getByText(/allow: Cancel job/)).toBeInTheDocument()
    expect(screen.getByRole("region", { name: "Installed plugins" })).toHaveTextContent("Installed Example")
    expect(screen.getByRole("region", { name: "Installed plugins" })).toHaveTextContent("Read examples")
    expect(screen.getByRole("region", { name: "Installed plugins" })).toHaveTextContent("read_example")
    expect(screen.getByRole("region", { name: "Available plugins" })).toHaveTextContent("Available Example")
    expect(screen.getByRole("link", { name: "Manage plugins" })).toHaveAttribute("href", "/admin/plugins")

    fireEvent.click(screen.getByRole("button", { name: "Revoke now" }))
    await waitFor(() => expect(screen.queryByRole("button", { name: "Revoke now" })).not.toBeInTheDocument())
    expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("/approval_delegations/9/revoke"), expect.objectContaining({ method: "POST" }))
  })
})

const hubPreview = {
  valid: true,
  errors: [],
  warnings: [],
  digest: "hub-digest",
  draft: {
    policy: "allow",
    duration: "permanent",
    role: "chat:planner",
    subject: { type: "interactive_chat", id: null, subject_type: null, repository_id: null },
    capability: "syrus.jobs@v1",
    operation: "cancel@v1",
    resource_scope: {},
    resource_scope_label: "All resources",
    constraints: {},
    chat_session_id: null,
    job_id: null,
    expires_at: null,
    rationale: null
  },
  summary: { allows: ["Allows interactive chats to run cancel@v1."], excludes: ["Excludes every other operation and capability."] },
  ceiling: { maximum_autonomy: "permanent", maximum_duration_seconds: null, permanent_allowed: true, limited_by: null },
  examples: { matches: ["interactive chats running cancel@v1."], non_matches: ["Anyone else."] }
}
const hubOptions = {
  capability: "syrus.jobs@v1",
  operation: "cancel@v1",
  policies: ["allow", "ask", "deny"],
  risk: "medium",
  subject_types: [{ type: "interactive_chat", requires_id: false, requires_repository: false, roles: ["chat:planner"], exact_agent: false }],
  resource_scope: { type: "none", options: null },
  constraint_fields: {},
  authority_durations: ["chat_session", "job", "permanent"],
  maximum_autonomy: "permanent",
  maximum_duration_seconds: null,
  permanent_allowed: true,
  ceilings: []
}

function mockHub() {
  return vi.spyOn(globalThis, "fetch").mockImplementation((input) => {
    const path = String(input)
    if (path.includes("/permission_rule_drafts/options")) return Promise.resolve(jsonResponse({ options: hubOptions }))
    if (path.endsWith("/permission_rule_drafts/preview") || path.endsWith("/permission_rule_drafts/from_request"))
      return Promise.resolve(jsonResponse({ preview: hubPreview }))
    if (path.endsWith("/permission_rule_drafts/apply"))
      return Promise.resolve(
        jsonResponse(
          {
            authority: { kind: "PermissionRule", id: 5, capability: "syrus.jobs@v1", operation: "cancel@v1" },
            permissions: payload()
          },
          201
        )
      )
    return Promise.resolve(jsonResponse(payload()))
  })
}

function renderRoute(entry = "/") {
  return render(
    <MemoryRouter initialEntries={[entry]}>
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <PermissionsSettingsRoute />
      </QueryClientProvider>
    </MemoryRouter>
  )
}

function payload() {
  return {
    permission_hub_mode: "advanced",
    profiles: [
      { key: "full_access@v1", label: "Full access", description: "Allow eligible capabilities." },
      { key: "ask_on_first_use@v1", label: "Ask on first use", description: "Ask first." },
      { key: "restricted@v1", label: "Restricted", description: "Deny consequential capabilities." }
    ],
    current_profiles: { interactive_chat: "ask_on_first_use@v1", coding_chat: null, local_chat: null },
    rules: [
      {
        id: 4,
        policy: "allow",
        capability: "syrus.jobs@v1",
        operation: "cancel@v1",
        subject_selector_type: "interactive_chat",
        subject_selector_id: null,
        resource_scope: {},
        resource_scope_label: "All resources",
        resource_type: "none",
        rationale: null,
        revoked_at: null,
        editable: true,
        owner: { kind: "user", id: 1, name: "Thomas" }
      }
    ],
    inherited: [
      {
        capability: "attach_repository@v1",
        operation: "attach_repository/attach_repository@v1",
        effects: ["internal_write"],
        presentation: {
          capability_name: "Attach Repository",
          capability_description: "Permits access to repository bindings.",
          operation_name: "Attach Repository",
          operation_description: "Permits an agent to attach a repository."
        },
        risk: "medium",
        defaults: { "chat:planner": "ask" },
        requestable_roles: ["chat:planner"],
        authority_durations: ["invocation"],
        matrix_states: { interactive_chat: "ask", coding_chat: "deny", local_chat: "deny" },
        presets: [],
        owner: { kind: "provider", name: "attach_repository@v1" },
        editable: false,
        explanation: "role_default"
      },
      {
        capability: "syrus.jobs@v1",
        operation: "cancel@v1",
        effects: ["internal_write"],
        presentation: {
          capability_name: "Syrus Jobs",
          capability_description: "Permits access to Syrus jobs.",
          operation_name: "Cancel Job",
          operation_description: "Permits an agent to cancel a job."
        },
        risk: "medium",
        defaults: { "chat:planner": "ask" },
        requestable_roles: ["chat:planner"],
        authority_durations: ["invocation", "permanent"],
        matrix_states: { interactive_chat: "ask", coding_chat: "deny", local_chat: "deny" },
        presets: [],
        owner: { kind: "provider", name: "syrus" },
        editable: false,
        explanation: "role_default"
      }
    ]
  }
}

function historyPayload() {
  return {
    filter: { and: [] },
    filter_schema: [
      { field: "capability", label: "Capability or operation", bucket: "text", operators: ["contains", "is"] },
      { field: "outcome", label: "Outcome", bucket: "enum", operators: ["is"], values: ["approved", "denied"] },
      { field: "actor", label: "Agent or role", bucket: "text", operators: ["contains", "is"] },
      { field: "context", label: "Chat or job", bucket: "text", operators: ["contains", "is"] },
      { field: "occurred_at", label: "Date", bucket: "date", operators: ["between"], date_precision: "datetime" }
    ],
    leases_pagination: { page: 1, per_page: 25, total: 1, total_pages: 1, has_more: false },
    history_pagination: { page: 1, per_page: 25, total: 1, total_pages: 1, has_more: false },
    active_leases: [
      {
        id: 9,
        capability: "syrus.jobs@v1",
        operation: "cancel@v1",
        subject: "workflow_role",
        duration: "job",
        resource_type: "job",
        resource_scope: { job_id: 12 },
        used_count: 1,
        max_uses: 3,
        expires_at: null,
        revoked_at: null,
        issued_at: "2026-11-02T10:00:00Z",
        issued_by: { type: "User", id: 1, label: "Thomas" },
        revoked_by: null,
        origin: { type: "Job", id: 12, label: "Fix stuck job" }
      }
    ],
    history: [
      {
        type: "request",
        id: 8,
        occurred_at: "2026-11-02T10:00:00Z",
        state: "confirmed",
        escalated: true,
        non_actionable_reason: null,
        origins: [{ label: "Fix stuck job" }],
        items: [
          {
            id: 2,
            capability: "syrus.jobs@v1",
            operation: "cancel@v1",
            state: "approved",
            selected_duration: "job",
            decision_reason: "Operator approved",
            evidence: { api_token: "[redacted]" }
          }
        ]
      }
    ]
  }
}
