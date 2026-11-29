import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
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

describe("EnvironmentNetworkRules", () => {
  afterEach(() => vi.restoreAllMocks())

  it("lists existing rules and creates a destination through the session API", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(jsonResponse(init?.method === "POST" ? { ...payload.rules[0], id: 2, host: "registry.example" } : payload))
      )
    renderPage()

    expect(await screen.findByText("github.com:443")).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "registry.example" } })
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(3))
    expect(String(fetchSpy.mock.calls[1][0])).toBe("/api/v1/app/admin/runtime_image_build_network_rules")
    expect(fetchSpy.mock.calls[1][1]?.method).toBe("POST")
    expect(JSON.parse(String(fetchSpy.mock.calls[1][1]?.body))).toMatchObject({
      source_class: "source_host",
      host: "registry.example",
      port: 443,
      enabled: true
    })
  })

  it("creates an internal mirror scoped to an optional ecosystem", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(
          jsonResponse(
            init?.method === "POST"
              ? { ...payload.rules[0], id: 2, source_class: "internal_mirror", host: "npm.internal", ecosystem: "npm", required: true }
              : payload
          )
        )
      )
    renderPage()
    await screen.findByText("github.com:443")

    fireEvent.change(screen.getByLabelText("Destination type"), { target: { value: "internal_mirror" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "npm.internal" } })
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "npm" } })
    fireEvent.click(screen.getByLabelText("Required mirror"))
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(3))
    expect(JSON.parse(String(fetchSpy.mock.calls[1][1]?.body))).toMatchObject({ source_class: "internal_mirror", ecosystem: "npm", required: true })
  })

  it("creates an OS mirror with the ecosystem used by scoped mirror enforcement", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(
          jsonResponse(
            init?.method === "POST" ? { ...payload.rules[0], id: 2, source_class: "os_mirror", host: "deb.debian.org", ecosystem: "debian" } : payload
          )
        )
      )
    renderPage()
    await screen.findByText("github.com:443")

    fireEvent.change(screen.getByLabelText("Destination type"), { target: { value: "os_mirror" } })
    fireEvent.change(screen.getByLabelText("Host"), { target: { value: "deb.debian.org" } })
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "debian" } })
    fireEvent.click(screen.getByRole("button", { name: "Add rule" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(3))
    expect(JSON.parse(String(fetchSpy.mock.calls[1][1]?.body))).toMatchObject({ source_class: "os_mirror", ecosystem: "debian" })
  })

  it("preserves and updates an existing internal mirror ecosystem", async () => {
    const scopedPayload = {
      ...payload,
      rules: [{ ...payload.rules[0], source_class: "internal_mirror", host: "npm.internal", ecosystem: "npm", required: true }]
    }
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) =>
        Promise.resolve(jsonResponse(init?.method === "PATCH" ? { ...scopedPayload.rules[0], ecosystem: "pypi" } : scopedPayload))
      )
    renderPage()
    await screen.findByText("npm.internal:443")

    fireEvent.click(screen.getByRole("button", { name: "Edit" }))
    expect(screen.getByLabelText("Ecosystem")).toHaveValue("npm")
    expect(screen.getByLabelText("Required mirror")).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Ecosystem"), { target: { value: "pypi" } })
    fireEvent.click(screen.getByRole("button", { name: "Save rule" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(3))
    expect(fetchSpy.mock.calls[1][1]?.method).toBe("PATCH")
    expect(JSON.parse(String(fetchSpy.mock.calls[1][1]?.body))).toMatchObject({ ecosystem: "pypi", required: true })
  })
})
