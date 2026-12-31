import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi } from "vitest"
import { AdminPermissionModel } from "./AdminPermissionModel"
import { jsonResponse } from "@app/testSupport"
import { permissionResetScopes } from "../api/adminPermissionFactoryReset"

const preview = {
  scope_type: "instance" as const,
  scope_id: null,
  default_version: "permissions-factory@v1",
  counts: {
    rules: 3,
    leases: 2,
    authorized_invocations: 1,
    pending_requests: 1,
    resumptions: 1,
    profile_selections: 2,
    factory_rules_to_create: 4,
    factory_presets_to_create: 0
  },
  confirmation_digest: "digest",
  retained_data: ["audit_history", "users", "repositories", "jobs", "workflows", "permission_reset_audits"],
  instance_confirmation: "RESET INSTANCE"
}

function renderPage() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <AdminPermissionModel />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("AdminPermissionModel", () => {
  it("requires preview and typed confirmation before applying an instance reset", async () => {
    const result = {
      outcome: "succeeded",
      changed: true,
      counts: preview.counts,
      audit: { id: 42, completed_at: "2026-11-04T12:00:00Z", default_version: preview.default_version }
    }
    const endpoint = "/api/v1/app/admin/permission_factory_resets"
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (path) => jsonResponse(path === `${endpoint}/preview` ? preview : result))
    renderPage()

    fireEvent.change(screen.getByLabelText("Scope"), { target: { value: "instance" } })
    expect(screen.queryByLabelText("Scope identifier")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Preview reset" }))

    expect(await screen.findByRole("heading", { name: "Destructive reset preview" })).toBeInTheDocument()
    expect(screen.getByLabelText("Exact reset counts")).toHaveTextContent("Active rules to revoke3")
    expect(screen.getByText("Permission rule and lease audit history")).toBeInTheDocument()
    const apply = screen.getByRole("button", { name: "Apply factory reset" })
    expect(apply).toBeDisabled()

    fireEvent.change(screen.getByLabelText("Type RESET INSTANCE to enable the instance-wide reset"), { target: { value: "RESET INSTANCE" } })
    expect(apply).toBeEnabled()
    fireEvent.click(apply)

    expect(await screen.findByRole("status")).toHaveTextContent("Factory reset completed. Audit record #42.")
    const applyRequest = fetchSpy.mock.calls.find(([path]) => path === endpoint)
    expect(applyRequest?.[1]?.method).toBe("POST")
    expect(JSON.parse(String(applyRequest?.[1]?.body))).toMatchObject({
      scope_type: "instance",
      scope_id: null,
      confirmation_digest: preview.confirmation_digest,
      typed_confirmation: "RESET INSTANCE"
    })
  })

  it("labels every supported scope and disables preview until a target is selected", () => {
    renderPage()

    const scope = screen.getByLabelText("Scope")
    expect(scope).toHaveAccessibleName("Scope")
    const options = within(scope).getAllByRole("option")
    for (const value of permissionResetScopes) {
      const option = options.find((candidate) => candidate.getAttribute("value") === value)
      expect(option).toHaveAccessibleName()
    }
    for (const label of ["Chat", "Actor", "User", "Repository", "Whole instance"]) {
      expect(within(scope).getByRole("option", { name: label })).toBeInTheDocument()
    }
    expect(screen.getByRole("button", { name: "Preview reset" })).toBeDisabled()
  })

  it("previews only the selected target and discards the preview when editing", async () => {
    const endpoint = "/api/v1/app/admin/permission_factory_resets"
    const target = { id: "17", label: "Ada Lovelace (ada@example.org)" }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (path) => {
      if (String(path).startsWith(endpoint + "/targets?")) {
        const params = new URL(String(path), window.location.origin).searchParams
        return jsonResponse({ targets: params.get("scope_type") === "user" && params.get("q") === "Ada" ? [target] : [] })
      }
      return jsonResponse({ ...preview, scope_type: "user", scope_id: target.id, instance_confirmation: null })
    })
    renderPage()
    const search = screen.getByRole("combobox", { name: "Scope identifier" })
    const button = screen.getByRole("button", { name: "Preview reset" })
    fireEvent.focus(search)
    fireEvent.change(search, { target: { value: "Ada" } })
    expect(button).toBeDisabled()
    await screen.findByRole("option", { name: target.label })
    fireEvent.keyDown(search, { key: "ArrowDown" })
    fireEvent.keyDown(search, { key: "Enter" })
    expect(search).toHaveValue(target.label)
    fireEvent.click(button)
    await screen.findByRole("button", { name: "Apply factory reset" })
    const request = fetchSpy.mock.calls.find(([path]) => path === endpoint + "/preview")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ scope_type: "user", scope_id: "17" })

    fireEvent.change(search, { target: { value: "Ada" } })
    expect(button).toBeDisabled()
    expect(screen.queryByRole("button", { name: "Apply factory reset" })).not.toBeInTheDocument()
    fireEvent.click(await screen.findByRole("option", { name: target.label }))
    expect(button).toBeEnabled()
    fireEvent.change(screen.getByLabelText("Scope"), { target: { value: "repository" } })
    expect(screen.getByRole("combobox", { name: "Scope identifier" })).toHaveValue("")
    fireEvent.change(screen.getByRole("combobox", { name: "Scope identifier" }), { target: { value: "unknown" } })
    expect(await screen.findByText("No matches")).toBeVisible()
    expect(button).toBeDisabled()
  })
})
