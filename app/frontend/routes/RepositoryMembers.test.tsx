import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { describe, expect, it, vi, afterEach } from "vitest"
import { RepositoryMembersSection } from "./RepositoryMembers"

function membershipsPayload(overrides: Record<string, unknown> = {}) {
  return {
    repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
    memberships: [
      {
        id: 10,
        role: "admin",
        agent_provider: null,
        created_at: "2026-01-01T00:00:00Z",
        github_permission_mismatch_reason: null,
        github_permission_mismatch_checked_at: null,
        user: { id: 1, email_address: "owner@example.com", name: "Ada Lovelace" }
      },
      {
        id: 11,
        role: "read",
        agent_provider: null,
        created_at: "2026-01-02T00:00:00Z",
        github_permission_mismatch_reason: null,
        github_permission_mismatch_checked_at: null,
        user: { id: 2, email_address: "reader@example.com", name: "Grace Hopper" }
      }
    ],
    team_grants: [],
    github_collaborator_discrepancies: [],
    ...overrides
  }
}

function grantForm(field: string) {
  return within(screen.getByLabelText<HTMLInputElement>(field).form!)
}

function renderSection(payload = membershipsPayload()) {
  const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <RepositoryMembersSection repositoryId={1} />
    </QueryClientProvider>
  )
  return fetchSpy
}

describe("RepositoryMembersSection", () => {
  afterEach(() => vi.restoreAllMocks())

  it("lists current members with their roles", async () => {
    renderSection()

    expect(await screen.findByText("Ada Lovelace")).toBeInTheDocument()
    expect(screen.getByText("owner@example.com")).toBeInTheDocument()
    expect(screen.getByText("Grace Hopper")).toBeInTheDocument()
    expect(screen.getByText("reader@example.com")).toBeInTheDocument()
  })

  it("adds a member by email at the chosen role", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/repositories/1/memberships" && init?.method === "POST") {
        return Promise.resolve(
          jsonResponse({
            membership: {
              id: 12,
              role: "write",
              created_at: "2026-01-03T00:00:00Z",
              github_permission_mismatch_reason: null,
              github_permission_mismatch_checked_at: null,
              user: { id: 3, email_address: "writer@example.com", name: "Writer Person" }
            },
            message: "writer@example.com added as write."
          })
        )
      }
      return Promise.resolve(jsonResponse(membershipsPayload()))
    })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <RepositoryMembersSection repositoryId={1} />
      </QueryClientProvider>
    )

    await screen.findByText("Ada Lovelace")

    fireEvent.change(screen.getByLabelText("Email"), { target: { value: "writer@example.com" } })
    fireEvent.change(grantForm("Email").getByLabelText("Role"), { target: { value: "write" } })
    fireEvent.click(grantForm("Email").getByRole("button", { name: "Add" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/memberships", expect.objectContaining({ method: "POST" }))
    })
    expect(await screen.findByText("Writer Person")).toBeInTheDocument()
  })

  it("renders the role select as a compact, non-full-width control", async () => {
    renderSection()

    await screen.findByText("Ada Lovelace")
    const select = screen.getByDisplayValue("Admin")
    // Regression guard: appending "w-auto" after inputClass()'s "w-full" lost
    // the CSS specificity tie (Tailwind emits w-full after w-auto), so the
    // select silently stayed full width and squeezed the member row's name/
    // email column down to one character per line.
    expect(select.className).toMatch(/\bw-auto\b/)
    expect(select.className).not.toMatch(/\bw-full\b/)
  })

  it("uses semantic brand tokens for the add-member primary action", async () => {
    renderSection()

    await screen.findByText("Ada Lovelace")
    const addButton = grantForm("Email").getByRole("button", { name: "Add" })

    expect(addButton.className).toContain("bg-brand")
    expect(addButton.className).toContain("text-on-brand")
    expect(addButton.className).toContain("hover:opacity-90")
    expect(addButton.className).toContain("disabled:opacity-60")
    expect(addButton.className).not.toContain("bg-blue-600")
    expect(addButton.className).not.toContain("bg-blue-500")
    expect(addButton.className).not.toContain("text-white")
  })

  it("changes an existing member's role", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/repositories/1/memberships/11" && init?.method === "PATCH") {
        return Promise.resolve(jsonResponse({ membership: { ...membershipsPayload().memberships[1], role: "write" }, message: "Role updated to write." }))
      }
      return Promise.resolve(jsonResponse(membershipsPayload()))
    })

    renderSection()
    await screen.findByText("Grace Hopper")

    const selects = screen.getAllByDisplayValue("Read")
    fireEvent.change(selects[0], { target: { value: "write" } })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/memberships/11", expect.objectContaining({ method: "PATCH" }))
    })
  })

  describe("team grants", () => {
    it("lists existing team grants", async () => {
      renderSection(
        membershipsPayload({
          team_grants: [{ id: 20, role: "write", created_at: "2026-01-04T00:00:00Z", team: { id: 5, name: "Platform" } }]
        })
      )

      expect(await screen.findByText("Platform")).toBeInTheDocument()
    })

    it("grants a team access by name at the chosen role", async () => {
      const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
        const url = String(input)
        if (url === "/api/v1/app/repositories/1/team_grants" && init?.method === "POST") {
          return Promise.resolve(
            jsonResponse({
              team_grant: { id: 20, role: "write", created_at: "2026-01-04T00:00:00Z", team: { id: 5, name: "Platform" } },
              message: "Platform added as write."
            })
          )
        }
        return Promise.resolve(jsonResponse(membershipsPayload()))
      })
      const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      render(
        <QueryClientProvider client={client}>
          <RepositoryMembersSection repositoryId={1} />
        </QueryClientProvider>
      )

      await screen.findByText("Ada Lovelace")

      fireEvent.change(screen.getByLabelText("Team name"), { target: { value: "Platform" } })
      fireEvent.click(grantForm("Team name").getByRole("button", { name: "Add" }))

      await waitFor(() => {
        expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/team_grants", expect.objectContaining({ method: "POST" }))
      })
      expect(await screen.findByText("Platform")).toBeInTheDocument()
    })

    it("removes a team grant after confirmation", async () => {
      const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
        const url = String(input)
        if (url === "/api/v1/app/repositories/1/team_grants/20" && init?.method === "DELETE") {
          return Promise.resolve(jsonResponse({ id: 20, message: "Platform removed." }))
        }
        return Promise.resolve(
          jsonResponse(
            membershipsPayload({
              team_grants: [{ id: 20, role: "write", created_at: "2026-01-04T00:00:00Z", team: { id: 5, name: "Platform" } }]
            })
          )
        )
      })
      const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      render(
        <QueryClientProvider client={client}>
          <RepositoryMembersSection repositoryId={1} />
        </QueryClientProvider>
      )

      const member = (await screen.findByText("Platform")).closest("li")!
      fireEvent.click(within(member).getByRole("button", { name: "Remove" }))
      const confirm = within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" })
      expect(confirm).toHaveClass("bg-danger")
      fireEvent.click(confirm)

      await waitFor(() => {
        expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/team_grants/20", expect.objectContaining({ method: "DELETE" }))
      })
    })
  })

  describe("remove", () => {
    it("asks for confirmation and calls the delete API", async () => {
      const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
        const url = String(input)
        if (url === "/api/v1/app/repositories/1/memberships/11" && init?.method === "DELETE") {
          return Promise.resolve(jsonResponse({ id: 11, message: "Member removed." }))
        }
        return Promise.resolve(jsonResponse(membershipsPayload()))
      })
      const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      render(
        <QueryClientProvider client={client}>
          <RepositoryMembersSection repositoryId={1} />
        </QueryClientProvider>
      )

      const member = (await screen.findByText("Grace Hopper")).closest("li")!
      fireEvent.click(within(member).getByRole("button", { name: "Remove" }))
      const confirm = within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" })
      expect(confirm).toHaveClass("bg-danger")
      fireEvent.click(confirm)
      await waitFor(() => {
        expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/memberships/11", expect.objectContaining({ method: "DELETE" }))
      })
    })
  })

  describe("GitHub permission mismatch signals", () => {
    it("shows a warning badge on a member with a mismatch reason", async () => {
      renderSection(
        membershipsPayload({
          memberships: [
            {
              ...membershipsPayload().memberships[0],
              github_permission_mismatch_reason: "not_a_github_collaborator",
              github_permission_mismatch_checked_at: "2026-01-05T00:00:00Z"
            },
            membershipsPayload().memberships[1]
          ]
        })
      )

      expect(await screen.findByText("GitHub mismatch")).toBeInTheDocument()
    })

    it("does not show a warning badge when there is no mismatch", async () => {
      renderSection()

      await screen.findByText("Ada Lovelace")
      expect(screen.queryByText("GitHub mismatch")).not.toBeInTheDocument()
    })

    it("lists GitHub-only collaborators with write+ access and no Syrus membership", async () => {
      renderSection(
        membershipsPayload({
          github_collaborator_discrepancies: [{ id: 1, github_login: "external-dev", github_permission: "write", checked_at: "2026-01-05T00:00:00Z" }]
        })
      )

      expect(await screen.findByText("GitHub-only collaborators")).toBeInTheDocument()
      expect(screen.getByText("@external-dev")).toBeInTheDocument()
    })

    it("hides the GitHub-only collaborators section when there are none", async () => {
      renderSection()

      await screen.findByText("Ada Lovelace")
      expect(screen.queryByText("GitHub-only collaborators")).not.toBeInTheDocument()
    })
  })
})
