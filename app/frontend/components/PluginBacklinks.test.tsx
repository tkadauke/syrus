import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { expect, it, vi } from "vitest"
import { jsonResponse } from "../testSupport"
import { PluginBacklinks } from "./PluginBacklinks"

it("only queries advertised target types and removes backlinks when the provider disappears", async () => {
  const client = new QueryClient()
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ links: [{ path: "/records/2", label: "Related record" }] }))
  try {
    const key = ["sidebar", "plugin_pages"]
    const page = { id: "related", label: "Records", backlinks_api_path: "/api/v1/app/related", backlink_types: ["job"] }
    client.setQueryData(key, { pages: [page] })
    const { rerender } = render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PluginBacklinks type="epic" id={1} />
        </MemoryRouter>
      </QueryClientProvider>
    )
    expect(fetch).not.toHaveBeenCalled()
    rerender(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <PluginBacklinks type="job" id={1} />
        </MemoryRouter>
      </QueryClientProvider>
    )
    expect(await screen.findByRole("link", { name: "Related record" })).toHaveAttribute("href", "/records/2")
    expect(String(fetch.mock.calls[0][0])).toContain("target_type=job&target_ref=1")
    client.setQueryData(key, { pages: [] })
    await vi.waitFor(() => expect(screen.queryByRole("navigation")).toBeNull())
  } finally {
    fetch.mockRestore()
  }
})

it("batches execution rows by type and routes each result only to its own row", async () => {
  const client = new QueryClient()
  const page = { id: "related", label: "Records", backlinks_api_path: "/api/v1/app/related", backlink_types: ["workflow", "run"] }
  client.setQueryData(["sidebar", "plugin_pages"], { pages: [page] })
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const type = new URL(String(input), window.location.origin).searchParams.get("target_type")
    return jsonResponse({ targets: { 2: { links: [{ path: "/records/2", label: type + " record" }] } } })
  })
  try {
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          {["workflow", "run"].map((type) => (
            <div key={type}>
              <PluginBacklinks type={type} id={1} />
              <PluginBacklinks type={type} id={2} />
            </div>
          ))}
        </MemoryRouter>
      </QueryClientProvider>
    )
    expect(await screen.findByRole("link", { name: "workflow record" })).toBeInTheDocument()
    expect(await screen.findByRole("link", { name: "run record" })).toBeInTheDocument()
    expect(fetch).toHaveBeenCalledTimes(2)
    for (const [url] of fetch.mock.calls) expect(String(url)).toContain("target_refs=1,2")
  } finally {
    fetch.mockRestore()
  }
})
