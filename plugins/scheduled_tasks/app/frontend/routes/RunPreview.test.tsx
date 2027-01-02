import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import ScheduledTasksPage from "./ScheduledTasksPage"

afterEach(() => vi.restoreAllMocks())

it.each([
  ["scheduled_tasks", "preview", "Preview upcoming runs"],
  ["cron_templates", "previewTemplate", "Preview template"]
])("shows %s occurrences in their saved timezone without opening an editor", async (path, command, title) => {
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    const body = JSON.parse(String(init?.body ?? "{}"))
    if (String(url).endsWith("/scheduled_tasks/actions") && body.command === command && body.target.id === "7" && body.target.revision === "v1") {
      return jsonResponse({ name: "Weekly review", timezone: "Europe/Berlin", runs: ["2030-05-06T07:00:00Z"] })
    }
    return jsonResponse({}, 404)
  })
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/app-shell/" + path + "/7?preview=1&account=1&revision=v1"]}>
        <Routes>
          <Route path={"/app-shell/" + path + "/:id"} element={<ScheduledTasksPage />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByRole("dialog", { name: title })).toBeInTheDocument()
  expect(await screen.findByText(/Weekly review · Europe\/Berlin/)).toBeInTheDocument()
  expect(screen.getByRole("listitem")).toHaveTextContent(/9:00/)
  fireEvent.click(screen.getByRole("button", { name: "Close" }))
  expect(screen.queryByRole("dialog")).toBeNull()
})
