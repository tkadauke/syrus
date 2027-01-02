import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within } from "@testing-library/react"
import { expect, it, vi, onTestFinished } from "vitest"
import { jsonResponse } from "../../testSupport"
import { RepositoryOperation } from "./RepositoryOperation"

it("reviews the team, role and repository and only submits after approval", async () => {
  const fetch = vi.fn(async () => jsonResponse({ message: "ok" }))
  vi.stubGlobal("fetch", fetch)
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <RepositoryOperation repo={9} slug="acme/widgets" operation="grant" />
    </QueryClientProvider>
  )
  fireEvent.change(screen.getByLabelText("Team name"), { target: { value: "Support" } })
  fireEvent.change(screen.getByRole("combobox"), { target: { value: "write" } })
  const submit = screen.getByRole("button", { name: "Grant team access" })
  fireEvent.click(submit)
  const dialog = await screen.findByRole("dialog")
  expect(dialog.textContent).toContain("acme/widgets · Support · Write")
  fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }))
  expect(fetch).not.toHaveBeenCalled()
  fireEvent.click(submit)
  fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Grant team access" }))
  expect(await screen.findByText("Request accepted")).toBeTruthy()
  expect(fetch).toHaveBeenCalledWith(
    "/api/v1/app/repositories/9/team_grants",
    expect.objectContaining({ method: "POST", body: JSON.stringify({ team_name: "Support", role: "write" }) })
  )
})

it.each([
  ["role", "Change member role", "memberships/81", "PATCH"],
  ["removeMember", "Remove member", "memberships/81", "DELETE"],
  ["editGrant", "Edit team grant", "team_grants/82", "PATCH"],
  ["revoke", "Revoke team access", "team_grants/82", "DELETE"],
  ["removeApprover", "Remove final approver", "final_approvers/83", "DELETE"]
])("submits %s only for the reviewed grant", async (operation, label, endpoint, method) => {
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } })
  const member = { id: 81, role: "write", user: { email_address: "member@example.org" } }
  client.setQueryData(["repositories", "9", "memberships"], { memberships: [member], team_grants: [{ id: 82, role: "write", team: { name: "Editors" } }] })
  client.setQueryData(["repositories", 9, "final_approvers"], { final_approvers: [{ ...member, id: 83 }] })
  const fetch = vi.fn(async () =>
    jsonResponse({
      memberships: [member],
      team_grants: [{ id: 82, role: "write", team: { name: "Editors" } }],
      final_approvers: [{ ...member, id: 83 }],
      message: "ok"
    })
  )
  vi.stubGlobal("fetch", fetch)
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  render(
    <QueryClientProvider client={client}>
      <RepositoryOperation repo={9} slug="acme/widgets" operation={operation} />
    </QueryClientProvider>
  )
  const option = screen.getByRole("option", { name: /member@example.org|Editors/ })
  fireEvent.change(option.parentElement!, { target: { value: (option as HTMLOptionElement).value } })
  fireEvent.click(screen.getByRole("button", { name: label }))
  const dialog = await screen.findByRole("dialog")
  expect(dialog.textContent).toContain(option.textContent)
  fireEvent.click(within(dialog).getByRole("button", { name: label }))
  expect(await screen.findByText("Request accepted")).toBeTruthy()
  expect(fetch).toHaveBeenCalledWith("/api/v1/app/repositories/9/" + endpoint, expect.objectContaining({ method }))
})
