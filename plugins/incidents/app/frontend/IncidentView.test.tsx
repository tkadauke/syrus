import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import Incidents from "./routes/Incidents"
import RepositoryIncidents from "./repo_tabs/RepositoryIncidents"
import IncidentPreviewCard from "./slugPreviewCards/INC.IncidentPreviewCard"

const incident = { display_id: "INC-7", title: "Delayed builds", level: "L2", web_path: "/incidents/INC-7" }

function visit(path: string) {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route path="/incidents/:id" element={<Incidents />} />
          <Route path="/repositories/:repositoryId/plugin/incidents" element={<RepositoryIncidents />} />
          <Route path="/preview" element={<IncidentPreviewCard id={7} />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => {
  vi.restoreAllMocks()
  resetApiClientStateForTests()
})

it("links the repository list to the stable reference", async () => {
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ incidents: [incident] }))
  visit("/repositories/3/plugin/incidents")
  expect(await screen.findByRole("link", { name: incident.title })).toHaveAttribute("href", incident.web_path)
  expect(String(fetch.mock.calls[0][0])).toContain("/api/v1/app/repositories/3/incidents")
})

it("loads a readable alias and shows a planned objective", async () => {
  vi.spyOn(window, "fetch").mockResolvedValue(
    jsonResponse({
      incident: { ...incident, level: "L4", planned: true, objective: "Practice recovery", repositories: [] }
    })
  )
  visit("/incidents/practice")
  expect(await screen.findByText("Practice recovery")).toBeInTheDocument()
})

it("uses only the scoped preview endpoint and renders title markup as text", async () => {
  const title = "<b>Delayed builds</b>"
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ incident: { ...incident, title } }))
  visit("/preview")
  expect(await screen.findByText(title)).toBeInTheDocument()
  expect(String(fetch.mock.calls[0][0])).toContain("/api/v1/app/incidents/7/preview")
})
