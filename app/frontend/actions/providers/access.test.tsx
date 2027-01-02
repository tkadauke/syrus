import { ProviderAccountsPanel } from "../../components/ProviderAccountsPanel"
import type { CredentialsPayload } from "../../api/credentials"
import { PermissionsSettingsRoute } from "../../routes/PermissionsSettings"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, onTestFinished, vi } from "vitest"
import type { ReactNode } from "react"
import { ActionScope, useActionContext, useActionPublisher } from "../ActionScope"
import { ActionClient } from "../client"
import { useAccessActions, type Binding } from "../accessOwners"
import { scope } from "../testing"
import { jsonResponse } from "../../testSupport"
import { ProviderRoutingRulesEditor } from "../../components/ProviderRoutingRulesEditor"
import { PermissionInboxRoute } from "../../routes/PermissionInbox"
import type { Target } from "../types"

afterEach(() => vi.restoreAllMocks())

const target = { type: "permission_request", id: "8", revision: "before" }
const keys = [
  "approveOnce",
  "deny",
  "similar",
  "review",
  "dismiss",
  "draft",
  "previewRule",
  "applyRule",
  "newRule",
  "editRule",
  "revokeRule",
  "previewProfile",
  "applyProfile",
  "startingProfile",
  "preset",
  "previewBulk",
  "applyBulk",
  "preferences",
  "delegate",
  "revokeDelegation",
  "explain",
  "addRouting",
  "editRouting",
  "deleteRouting",
  "reorder",
  "addAccount",
  "editAccount",
  "removeAccount",
  "testAccount"
]

function Fixture({ bindings }: { bindings: Binding[] }) {
  useAccessActions(bindings)
  useActionPublisher({ selection: [target] })
  return null
}

function mount(children: ReactNode, choices: Target[] = [target], visible = keys) {
  const writes: Array<{ path: string; body: unknown }> = []
  const request = {
    id: 8,
    action_revision: "before",
    state: "pending",
    actionable: true,
    purpose: "Review publication",
    items: [
      {
        id: 3,
        capability: "publish",
        operation: "post",
        requested_durations: ["invocation"],
        smart_option: {
          kind: "allow_job",
          duration: "job",
          breadth: "resource",
          digest: "review",
          summary: { allows: ["Publish in this Job"], excludes: ["Other Jobs"] },
          draft: {},
          ceiling: {},
          context: { operation: "post", resource_scope_label: "Release", duration: "job" }
        }
      }
    ]
  }
  vi.spyOn(globalThis, "fetch").mockImplementation(async (url, init) => {
    const path = String(url)
    if (path.endsWith("/actions/discover")) return jsonResponse({ rows: visible.map((key) => ({ key })) })
    if (path.endsWith("/actions/lookup")) return jsonResponse({ rows: choices.map((row) => ({ ...row, label: "Reviewed record" })) })
    if (path.includes("/permission_requests?")) return jsonResponse({ requests: [request], pagination: { total_pages: 1 } })
    const profile = { key: "restricted@v1", label: "Restricted", description: "Restricted" }
    if (path.endsWith("/permission_rules/catalog")) return jsonResponse({ profiles: [profile], inherited: [] })
    if (path.endsWith("/preview_bulk"))
      return jsonResponse({
        preview: [{ policy: "revoke", subject: "Chat", capability: "publish", operation: "post", resource_scope_label: "Reports" }],
        confirmation_digest: "bulk-reviewed"
      })
    if (path.endsWith("/permission_rules"))
      return jsonResponse({
        rules: choices
          .filter((c) => c.type === "permission_rule")
          .map((c) => ({
            id: Number(c.id),
            action_revision: c.revision,
            policy: "allow",
            subject_selector_type: "interactive_chat",
            capability: "publish",
            operation: "post",
            owner: { name: "Owner" },
            editable: true,
            resource_scope: {}
          })),
        current_profiles: {},
        permission_hub_mode: "simple"
      })
    if (path.endsWith("/preview_profile"))
      return jsonResponse({ preview: { profile, subject_selector_type: "interactive_chat", revoked: [], replacements: [] }, confirmation_digest: "reviewed" })
    writes.push({ path, body: init?.body ? JSON.parse(String(init.body)) : null })
    if (path.endsWith("/from_request") || path.endsWith("/permission_rule_drafts/preview"))
      return jsonResponse({
        preview: {
          request_revision: "before",
          digest: "checked",
          valid: true,
          errors: [],
          warnings: [],
          summary: null,
          examples: null,
          ceiling: null,
          draft: {
            policy: "allow",
            duration: "job",
            subject: { type: "agent", id: "1" },
            capability: "publish",
            operation: "post",
            resource_scope: {},
            resource_scope_label: "Release",
            constraints: {},
            job_id: 2
          }
        }
      })
    if (path.includes("/permission_rule_drafts/options"))
      return jsonResponse({
        options: {
          capability: "publish",
          operation: "post",
          policies: ["allow"],
          risk: "low",
          subject_types: [],
          resource_scope: { type: "none" },
          constraint_fields: {},
          authority_durations: ["job"],
          ceilings: []
        }
      })
    return jsonResponse({ request: { ...request, state: "confirmed" } })
  })
  let client!: ActionClient
  function Host() {
    const store = useActionContext()!
    client = new ActionClient(store)
    return <>{children}</>
  }
  const view = render(
    <MemoryRouter initialEntries={[scope.route]}>
      <QueryClientProvider client={new QueryClient()}>
        <ActionScope bootstrap={{ current_user: { id: scope.account, admin: false, role: "user", locale: "en" }, app: {} }}>
          <Host />
        </ActionScope>
      </QueryClientProvider>
    </MemoryRouter>
  )
  onTestFinished(() => client.dispose())
  const signal = new AbortController().signal
  return { client, writes, signal, view, search: async (text = "") => (await client.search(text, signal)).filter((row) => row.id.startsWith("core.access.")) }
}

it("discovers each inventory command with its stable operation and owner workflow", async () => {
  const { search } = mount(<Fixture bindings={keys.map((key) => ({ key, run: vi.fn() }))} />)
  const rows = await search()
  expect(rows.map((row) => [row.inventory, row.key])).toEqual(keys.map((key, i) => [[444 + i], key]))
  for (const row of rows) expect(row.label).not.toContain("access_actions")
  expect(rows.filter((row) => row.flow === "confirmation").map((row) => row.key)).toEqual(["approveOnce", "deny", "deleteRouting"])
  expect(rows.filter((row) => row.flow === "direct").map((row) => row.key)).toEqual(["dismiss", "testAccount"])
})

it("requires confirmation for the current inbox request and grants only this invocation", async () => {
  const { client, search, writes } = mount(<PermissionInboxRoute />)
  await screen.findByText("Allow: Review publication?")
  const [row] = await search("Approve once")
  expect(row.target).toBe("current")
  const prepared = client.prepare(row)!
  expect(prepared.targets).toEqual([target])
  await prepared.execute()
  expect(writes).toEqual([])
  await act(async () => {
    await prepared.execute(true)
  })
  expect(writes).toContainEqual({
    path: "/api/v1/app/permission_requests/8/decide?action_account=1&action_revision=before",
    body: expect.objectContaining({ decision: "approved", duration: "invocation" })
  })
})

it("rejects a changed explicit choice and never substitutes another mounted request", async () => {
  const run = vi.fn()
  const choices = [target]
  const { client, search, signal } = mount(
    <Fixture
      bindings={[
        { key: "deny", target, run },
        { key: "deny", target: { ...target, id: "9" }, run }
      ]}
    />,
    choices
  )
  const [row] = await search("Deny request")
  const [choice] = await client.lookup(row, "", signal)
  const prepared = client.prepare(row, undefined, choice)!
  choices[0] = { ...target, revision: "after" }
  expect(await prepared.execute(true)).toMatchObject({ status: "cancelled" })
  expect(run).not.toHaveBeenCalled()
})

it("withdraws disabled provider operations and retires handoffs on unmount", async () => {
  const run = vi.fn()
  const visible = ["delegate"]
  const { search, client, view } = mount(<Fixture bindings={[{ key: "delegate", run }]} />, [], visible)
  const [row] = await search()
  visible.pop()
  expect(await client.prepare(row)!.execute()).toMatchObject({ status: "cancelled" })
  expect(await search()).toEqual([])
  visible.push("delegate")
  const prepared = client.prepare((await search())[0])!
  view.unmount()
  await prepared.execute()
  expect(run).not.toHaveBeenCalled()
})

it("opens the routing editor in its existing scope and allows cancellation without a write", async () => {
  const { search, client, writes } = mount(
    <ProviderRoutingRulesEditor
      title="Personal routing"
      description="Ordered rules"
      basePath="/api/v1/app/credentials/provider_routing_rules"
      queryKey={["routing"]}
      rules={[]}
    />
  )
  const [row] = await search("Add routing rule")
  expect((await search("Reorder rules"))[0].disabled).toBeTruthy()
  expect(client.prepare(row)).toBeUndefined()
  const fresh = (await search("Add routing rule"))[0]
  await act(async () => {
    await client.prepare(fresh)!.execute()
  })
  expect(screen.getByRole("dialog")).toBeTruthy()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("reviews the exact checkbox selection without deciding it on open or cancellation", async () => {
  const { client, search, writes } = mount(<PermissionInboxRoute />)
  fireEvent.click(await screen.findByRole("checkbox", { name: /Review publication/ }))
  const [row] = await search("Review selected requests")
  const prepared = client.prepare(row)!
  expect(prepared.targets).toEqual([target])
  await act(async () => {
    await prepared.execute()
  })
  expect(screen.getByRole("dialog", { name: "Review selected requests" }).textContent).toContain("#8")
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(writes).toEqual([])
})

it("routes every protected action to its owner without submitting palette input", async () => {
  const effects: string[] = []
  const { client, search } = mount(
    <Fixture
      bindings={keys.map((key) => ({
        key,
        run: () => {
          effects.push(key)
        }
      }))}
    />
  )
  for (const key of [
    "similar",
    "review",
    "applyRule",
    "newRule",
    "editRule",
    "revokeRule",
    "applyProfile",
    "startingProfile",
    "preset",
    "applyBulk",
    "delegate",
    "revokeDelegation",
    "addAccount",
    "editAccount",
    "removeAccount"
  ]) {
    const row = (await search()).find((row) => row.key === key)!
    expect(row.flow).toBe("protected")
    expect(await client.prepare(row, { confirmed: true })!.execute()).toMatchObject({ status: "handoff" })
    expect(effects.at(-1)).toBe(key)
  }
})

it("keeps profile application in the reviewed dialog and uses the preview digest", async () => {
  const { client, search, writes } = mount(<PermissionsSettingsRoute />)
  const choice = await screen.findByRole("button", { name: "Select" })
  expect(await search("Apply profile")).toEqual([])
  const [preview] = await search("Preview profile")
  await act(async () => {
    await client.prepare(preview)!.execute()
  })
  expect(document.activeElement).toBe(screen.getByRole("combobox", { name: /Profile for/ }))
  fireEvent.click(choice)
  const confirm = await screen.findByRole("button", { name: "Apply profile" })
  const [apply] = await search("Apply profile")
  await act(async () => {
    await client.prepare(apply)!.execute()
  })
  expect(document.activeElement).toBe(confirm)
  expect(writes).toEqual([])
  fireEvent.click(confirm)
  await waitFor(() =>
    expect(writes).toContainEqual({
      path: "/api/v1/app/permission_rules/apply_profile",
      body: {
        profile: "restricted@v1",
        subject_selector_type: "interactive_chat",
        confirmation_digest: "reviewed"
      }
    })
  )
})

it("opens the protected account editor and binds removal to the selected subscription", async () => {
  const account = {
    id: "account-a",
    action_revision: "before",
    name: "Office",
    provider_key: "codex",
    authentication_kind: "api_key",
    removable: true,
    enabled: true
  }
  const payload = { user: { agent_provider: "codex" }, options: { agent_providers: ["codex"] }, provider_accounts: [account] } as CredentialsPayload
  const { client, search, signal, writes } = mount(<ProviderAccountsPanel onNotice={() => {}} payload={payload} />, [
    { type: "provider_account", id: account.id, revision: "before" }
  ])
  for (const [command, title] of [
    ["Add provider account", "Add subscription"],
    ["Edit provider account", "Reconnect subscription"],
    ["Remove provider account", "Remove provider account"]
  ]) {
    const [row] = await search(command)
    const [choice] = await client.lookup(row, "", signal)
    await act(async () => {
      await client.prepare(row, { secret: "ignored" }, choice)!.execute()
    })
    const dialog = screen.getByRole("dialog", { name: title })
    expect(dialog.textContent).not.toContain("ignored")
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    expect(writes).toEqual([])
  }
  const [test] = await search("Test provider account")
  const [choice] = await client.lookup(test, "", signal)
  await act(async () => {
    await client.prepare(test, undefined, choice)!.execute()
  })
  expect(writes).toContainEqual({ path: "/api/v1/app/provider_accounts/account-a/test?action_account=1&action_revision=before", body: {} })
})

it("requires an explicit scope before drafting and keeps rule application in the reviewed editor", async () => {
  const { client, search, writes } = mount(<PermissionInboxRoute />)
  await screen.findByText("Allow: Review publication?")
  for (const label of ["Decide similar requests", "Draft rule from request"]) {
    const [row] = await search(label)
    await act(async () => {
      await client.prepare(row)!.execute()
    })
    const dialog = screen.getByRole("dialog", { name: label })
    expect(writes).toEqual([])
    if (label === "Decide similar requests") fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
    else fireEvent.click(within(dialog).getByRole("button", { name: /job/i }))
  }
  const confirm = await screen.findByRole("button", { name: "Save rule" })
  expect(writes).toContainEqual({
    path: "/api/v1/app/permission_rule_drafts/from_request",
    body: expect.objectContaining({ request_id: 8, item_id: 3, duration: "job", breadth: "resource" })
  })
  const [preview] = await search("Preview rule")
  await act(async () => {
    await client.prepare(preview)!.execute()
  })
  await waitFor(() => expect(confirm.hasAttribute("disabled")).toBe(false))
  const [apply] = await search("Apply rule")
  await act(async () => {
    await client.prepare(apply)!.execute()
  })
  expect(document.activeElement).toBe(confirm)
  expect(writes.some((row) => row.path.endsWith("/apply"))).toBe(false)
})

it("uses a revocation preview for the chosen rule and applies only its reviewed operations", async () => {
  const { client, search, signal, writes } = mount(<PermissionsSettingsRoute />, [{ type: "permission_rule", id: "42", revision: "before" }])
  await screen.findByRole("button", { name: "Select" })
  expect((await search("Preview bulk changes"))[0].disabled).toBeTruthy()
  const [row] = await search("Revoke rule")
  const [choice] = await client.lookup(row, "", signal)
  await act(async () => {
    await client.prepare(row, undefined, choice)!.execute()
  })
  const confirm = await screen.findByRole("button", { name: "Confirm changes" })
  const [apply] = await search("Apply bulk changes")
  await act(async () => {
    await client.prepare(apply)!.execute()
  })
  expect(document.activeElement).toBe(confirm)
  expect(writes).toEqual([])
  fireEvent.click(confirm)
  await waitFor(() =>
    expect(writes).toContainEqual({
      path: "/api/v1/app/permission_rules/bulk",
      body: { operations: [{ action: "revoke", id: 42 }], confirmation_digest: "bulk-reviewed" }
    })
  )
})
