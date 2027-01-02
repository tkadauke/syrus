import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, onTestFinished, vi } from "vitest"
import { ActionScope } from "../ActionScope"
import { actionHarness, scope } from "../testing"
import { ProposalActions } from "../../routes/chat/ProposalActions"
import type { ChatRecord } from "../../api/chats"
import { jsonResponse } from "../../testSupport"
import provider from "./chat_proposals"

const current = { type: "chat", id: "7", revision: "4" }
const chat = { id: 7, entity_revision: 4, title: "Planning" } as ChatRecord

function setup() {
  const harness = actionHarness({ source: "browser", commands: () => [] })
  onTestFinished(harness.dispose)
  harness.context.publish({ current })
  const writes: { path: string; body: Record<string, unknown> }[] = []
  const target = { type: "chat_pending_action", id: "9", revision: "1", label: "Cancel job" }
  const view = render(
    <MemoryRouter>
      <QueryClientProvider client={new QueryClient()}>
        <ActionScope>
          <ProposalActions chat={chat} prefix="" queryKey={["chats", "7", ""]} onNotice={() => {}} />
        </ActionScope>
      </QueryClientProvider>
    </MemoryRouter>
  )
  const commands = provider.commands(harness.context.snapshot())
  vi.stubGlobal("fetch", async (path: string, init: RequestInit) => {
    const body = JSON.parse(String(init.body || "{}"))
    if (path.endsWith("/discover")) return jsonResponse({ rows: commands.map(({ key }) => ({ key })) })
    if (path.endsWith("/lookup")) return jsonResponse({ rows: [target] })
    if (path.endsWith("/action_review")) {
      if (body.command === "withdraw")
        return jsonResponse({ review: "chosen", pending: { id: 9, label: target.label, state: "pending", action: "cancel_job" } })
      if (body.command === "propose_job") return jsonResponse({ review: "draft", repositories: [{ id: 3, slug: "team/web" }] })
      return jsonResponse({ review: "context", content: "Original" })
    }
    writes.push({ path, body })
    return jsonResponse({ completed: true })
  })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
  return { ...harness, commands, writes, view }
}

it("maps the inventory and never exposes the retired bare Epic command", async () => {
  const { commands, search } = setup()
  expect(commands.flatMap((row) => row.inventory)).toEqual([85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 726, 727, 728, 729, 730, 731, 732])
  const rows = await search()
  expect(rows.flatMap((row) => row.inventory)).toEqual(commands.flatMap((row) => row.inventory).filter((id) => id !== 727))
  expect(rows.find((row) => row.key === "confirm_group")).toMatchObject({ label: "Confirm group", group: "Proposal", target: "explicit" })
})

it("opens the chosen pending action for review and cancels without a write", async () => {
  const { client, signal, search, writes } = setup()
  const [row] = await search("Withdraw pending action")
  expect(client.prepare(row)).toBeUndefined()
  const [choice] = await client.lookup(row, "", signal)
  await act(async () => {
    await client.prepare(row, null, choice)!.execute()
  })
  expect(await screen.findByText("Cancel job")).toBeVisible()
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(screen.queryByRole("dialog")).toBeNull()
  expect(writes).toEqual([])
})

it("collects repository and placement and sends only a reviewed draft", async () => {
  const { client, search, writes } = setup()
  const [row] = await search("Propose job")
  await act(async () => {
    await client.prepare(row)!.execute()
  })
  fireEvent.change(await screen.findByLabelText(/Repository/), { target: { value: "3" } })
  fireEvent.change(screen.getByLabelText("Title"), { target: { value: "Fix spelling" } })
  fireEvent.change(screen.getByLabelText("Description"), { target: { value: "Check labels" } })
  fireEvent.change(screen.getByLabelText(/Run on/), { target: { value: "linux" } })
  expect(writes).toEqual([])
  fireEvent.click(screen.getByRole("button", { name: "Propose job" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(writes).toEqual([
    {
      path: "/api/v1/app/chats/7/automation",
      body: expect.objectContaining({
        action_review: "draft",
        repository_id: 3,
        os: "linux",
        title: "Fix spelling",
        body: "Check labels"
      })
    }
  ])
})

it("retires prepared commands after a chat change and an unmounted owner", async () => {
  const { client, search, context, view, writes } = setup()
  const [row] = await search("Update pinned context")
  const action = client.prepare(row)!
  context.update({ ...scope, route: "/chats/8" })
  view.unmount()
  expect(await action.execute()).toBeUndefined()
  expect(await search()).toEqual([])
  expect(writes).toEqual([])
})
