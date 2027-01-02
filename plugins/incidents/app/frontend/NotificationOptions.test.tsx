import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { NotificationsSettingsRoute } from "@app/routes/NotificationsSettings"
import { jsonResponse } from "@app/testSupport"

const panel = { id: "incidents.notifications", component: "incidents/NotificationOptions", order: 10 }
const choices = {
  repositories: [
    { id: 3, slug: "org/web" },
    { id: 5, slug: "org/api" }
  ],
  repository_ids: [3],
  levels: ["L1"],
  channels: ["mail"]
}

function visit() {
  return render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/notifications/settings"]}>
        <NotificationsSettingsRoute />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function settings(enabled = true) {
  return jsonResponse({ notification_preferences: { job_failed: true }, ui_panels: enabled ? [panel] : [] })
}

afterEach(() => vi.restoreAllMocks())

it("loads, edits and clears saved incident subscriptions independently of delivery settings", async () => {
  let saved = choices
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (String(url).endsWith("/notification_preferences")) return settings()
    if (!String(url).endsWith("/incident_preferences")) return jsonResponse({}, 404)
    if (init?.method === "POST") saved = { ...choices, ...JSON.parse(String(init.body)) }
    return jsonResponse(saved)
  })
  const page = visit()
  expect(await screen.findByRole("heading", { name: "Incident notifications" })).toBeVisible()
  expect(await screen.findByLabelText("org/web")).toBeChecked()
  expect(screen.getByRole("region", { name: "Incident notifications" })).toHaveAttribute("data-setting", "incident-title")
  expect(screen.getByLabelText("org/web").closest("[data-setting]")).toHaveAttribute("data-setting", "incident-repositories")
  expect(screen.getByLabelText("L1").closest("[data-setting]")).toHaveAttribute("data-setting", "incident-levels")
  expect(screen.getByLabelText(/Extra channels/).closest("[data-setting]")).toHaveAttribute("data-setting", "incident-channels")
  expect(screen.getByLabelText("L1")).toBeChecked()
  expect(screen.getByLabelText(/Extra channels/)).toHaveValue("mail")
  for (const label of ["org/web", "org/api", "L1", "L2"]) fireEvent.click(screen.getByLabelText(label))
  fireEvent.change(screen.getByLabelText(/Extra channels/), { target: { value: "mail, chat, " } })
  fireEvent.click(screen.getByRole("button", { name: "Save notifications" }))
  expect(await screen.findByText("Saved")).toBeVisible()
  expect(saved).toMatchObject({ repository_ids: [5], levels: ["L2"], channels: ["mail", "chat"] })

  page.unmount()
  const reloaded = visit()
  expect(await screen.findByLabelText("org/api")).toBeChecked()
  expect(screen.getByLabelText("L2")).toBeChecked()
  expect(screen.getByLabelText(/Extra channels/)).toHaveValue("mail, chat")
  fireEvent.click(screen.getByLabelText("org/api"))
  fireEvent.click(screen.getByLabelText("L2"))
  fireEvent.change(screen.getByLabelText(/Extra channels/), { target: { value: "" } })
  fireEvent.click(screen.getByRole("button", { name: "Save notifications" }))
  expect(await screen.findByText("Saved")).toBeVisible()
  expect(saved).toMatchObject({ repository_ids: [], levels: [], channels: [] })

  reloaded.unmount()
  visit()
  const section = within(await screen.findByRole("region", { name: "Incident notifications" }))
  expect(await section.findByLabelText(/Extra channels/)).toHaveValue("")
  for (const checkbox of section.getAllByRole("checkbox")) expect(checkbox).not.toBeChecked()
})

it("does not request incident preferences without a panel", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () => settings(false))
  visit()
  expect(await screen.findByLabelText("Notify me when a job fails")).toBeChecked()
  expect(screen.queryByText("Incident notifications")).toBeNull()
  expect(fetch.mock.calls.some(([url]) => String(url).includes("/incident_preferences"))).toBe(false)
})

it("keeps delivery controls available while subscriptions load", async () => {
  let finish!: (response: Response) => void
  const pending = new Promise<Response>((resolve) => {
    finish = resolve
  })
  vi.spyOn(window, "fetch").mockImplementation(async (url) => (String(url).endsWith("/incident_preferences") ? pending : settings()))
  visit()
  const section = within(await screen.findByRole("region", { name: "Incident notifications" }))
  expect(section.getByRole("status")).toBeVisible()
  expect(screen.getByLabelText("Notify me when a job fails")).toBeEnabled()
  finish(jsonResponse(choices))
  expect(await section.findByLabelText("org/web")).toBeChecked()
  expect(section.queryByRole("status")).toBeNull()
})

it.each(["GET", "POST"])("keeps %s failures inside incident settings", async (method) => {
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (String(url).endsWith("/notification_preferences")) return settings()
    return (init?.method ?? "GET") === method ? jsonResponse({}, 500) : jsonResponse(choices)
  })
  visit()
  const section = within(await screen.findByRole("region", { name: "Incident notifications" }))
  if (method === "POST") fireEvent.click(await section.findByRole("button", { name: "Save notifications" }))
  expect(await section.findByRole("alert")).toBeVisible()
  expect(screen.getByLabelText("Notify me when a job fails")).toBeEnabled()
})
