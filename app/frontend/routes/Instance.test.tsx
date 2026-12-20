import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import InstanceRoute from "./Instance"

afterEach(() => vi.restoreAllMocks())

it("remains a complete instance identity page with no plugin panels", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).includes("ui_slots")) return jsonResponse({ panels: [] })
    return jsonResponse({ app: { version: "1.2.3", revision: "abc123", built_at: null } })
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <InstanceRoute />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByRole("heading", { name: "About this Syrus" })).toBeInTheDocument()
  expect(await screen.findByText("1.2.3")).toBeInTheDocument()
  expect(screen.getByText("abc123")).toBeInTheDocument()
})
