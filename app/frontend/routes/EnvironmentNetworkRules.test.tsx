import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { AdminDestination } from "../components/settingsSearch/useSettingDestination"
import { jsonResponse } from "../testSupport"
import { EnvironmentNetworkRules } from "./EnvironmentNetworkRules"

const payload = {
  rules: [
    {
      id: 1,
      source_class: "source_host",
      host: "github.com",
      port: 443,
      path_prefix: "",
      ecosystem: "",
      required: false,
      enabled: true,
      note: "Source fetches"
    }
  ],
  source_classes: [
    {
      key: "source_host",
      ecosystem_configurable: false,
      ecosystem_required: false,
      ecosystem_options: null,
      path_scoped: false,
      allows_private_addresses: false,
      requirable: false,
      displaced_by_required_mirror: false
    },
    {
      key: "os_mirror",
      ecosystem_configurable: true,
      ecosystem_required: false,
      ecosystem_options: null,
      path_scoped: false,
      allows_private_addresses: false,
      requirable: false,
      displaced_by_required_mirror: true
    },
    {
      key: "internal_mirror",
      ecosystem_configurable: true,
      ecosystem_required: false,
      ecosystem_options: null,
      path_scoped: false,
      allows_private_addresses: true,
      requirable: true,
      displaced_by_required_mirror: false
    }
  ],
  language_ecosystems: ["npm", "pypi"]
}

function renderPage() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <MemoryRouter>
      <QueryClientProvider client={client}>
        <EnvironmentNetworkRules />
      </QueryClientProvider>
    </MemoryRouter>
  )
}

const rulesPath = "/api/v1/app/admin/runtime_image_build_network_rules"

function mockRules(initial = payload) {
  let rules = initial.rules
  return vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (String(input) === rulesPath && init?.method === "POST") {
      const created = { ...JSON.parse(String(init.body)), id: 2 }
      rules = [...rules, created]
      return jsonResponse(created)
    }
    if (String(input) === rulesPath + "/1" && init?.method === "PATCH") {
      const updated = { ...rules[0], ...JSON.parse(String(init.body)) }
      rules = [updated]
      return jsonResponse(updated)
    }
    return jsonResponse({ ...initial, rules })
  })
}

describe("EnvironmentNetworkRules", () => {
  afterEach(() => vi.restoreAllMocks())

  it("resets hidden mirror fields when search selects a different destination type", async () => {
    const requests = mockRules()
    const client = new QueryClient()
    const page = (id: string) => (
      <MemoryRouter>
        <QueryClientProvider client={client}>
          <AdminDestination.Provider value={{ id, key: id }}>
            <EnvironmentNetworkRules />
          </AdminDestination.Provider>
        </QueryClientProvider>
      </MemoryRouter>
    )
    const view = render(page("network-new-internal_mirror-required_mirror"))
    fireEvent.click(await screen.findByLabelText("Required mirror"))
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "npm" } })
    view.rerender(page("network-new-source_host-host"))
    expect(screen.queryByLabelText("Required mirror")).not.toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "source.example" } })
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))
    await screen.findByText("source.example:443")
    const request = requests.mock.calls.find(([url, init]) => url === rulesPath && init?.method === "POST")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ source_class: "source_host", required: false, ecosystem: "" })
  })

  it("lists existing rules and creates a destination through the session API", async () => {
    const fetchSpy = mockRules()
    renderPage()

    expect(await screen.findByText("github.com:443")).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "registry.example" } })
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))

    expect(await screen.findByText("registry.example:443")).toBeInTheDocument()
    const request = fetchSpy.mock.calls.find(([url, init]) => url === rulesPath && init?.method === "POST")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      source_class: "source_host",
      host: "registry.example",
      port: 443,
      enabled: true
    })
  })

  it("creates an internal mirror scoped to an optional ecosystem", async () => {
    const fetchSpy = mockRules()
    renderPage()
    await screen.findByText("github.com:443")

    fireEvent.change(screen.getByLabelText("Destination type"), { target: { value: "internal_mirror" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "npm.internal" } })
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "npm" } })
    fireEvent.click(screen.getByLabelText("Required mirror"))
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))

    expect(await screen.findByText("npm.internal:443")).toBeInTheDocument()
    const request = fetchSpy.mock.calls.find(([url, init]) => url === rulesPath && init?.method === "POST")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ source_class: "internal_mirror", ecosystem: "npm", required: true })
  })

  it("creates an OS mirror with the ecosystem used by scoped mirror enforcement", async () => {
    const fetchSpy = mockRules()
    renderPage()
    await screen.findByText("github.com:443")

    fireEvent.change(screen.getByLabelText("Destination type"), { target: { value: "os_mirror" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "deb.debian.org" } })
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "debian" } })
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))

    expect(await screen.findByText("deb.debian.org:443")).toBeInTheDocument()
    const request = fetchSpy.mock.calls.find(([url, init]) => url === rulesPath && init?.method === "POST")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ source_class: "os_mirror", ecosystem: "debian" })
  })

  it("preserves and updates an existing internal mirror ecosystem", async () => {
    const scopedPayload = {
      ...payload,
      rules: [{ ...payload.rules[0], source_class: "internal_mirror", host: "npm.internal", ecosystem: "npm", required: true }]
    }
    const fetchSpy = mockRules(scopedPayload)
    renderPage()
    await screen.findByText("npm.internal:443")

    fireEvent.click(screen.getByRole("button", { name: "Edit" }))
    expect(screen.getByLabelText("Ecosystem")).toHaveValue("npm")
    expect(screen.getByLabelText("Required mirror")).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "pypi" } })
    fireEvent.click(screen.getByRole("button", { name: "Save rule" }))

    expect(await screen.findByText(/· pypi/)).toBeInTheDocument()
    const request = fetchSpy.mock.calls.find(([url, init]) => url === rulesPath + "/1" && init?.method === "PATCH")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ ecosystem: "pypi", required: true })
  })
})
