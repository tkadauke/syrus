import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { ShortcutsProvider } from "../contexts/ShortcutsContext"
import { adminTargets, settingsPageTargets, sidebarTargets } from "./sidebarAdapter"
import { GoToProvider, type GoToProviderProps } from "./GoToProvider"
import { GoToTrigger } from "./GoToTrigger"
import { setShortcutDisabled } from "./goToKeys"

vi.mock("../api/adminPluginPages", () => ({ fetchAdminPluginPages: vi.fn().mockResolvedValue({ pages: [] }) }))

const items = [
  { id: "dashboard", label: "Dashboard", to: "/dashboard/jobs", icon: null },
  { id: "hidden_by_user", label: "Secret garden", to: "/garden", icon: null }
]

function Where() {
  return <output data-testid="where">{useLocation().pathname}</output>
}

function mount(props: Partial<GoToProviderProps> = {}, initial = "/dashboard/jobs") {
  return render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[initial]}>
        <ShortcutsProvider>
          <GoToProvider admin={false} enabled featureFlags={{}} prefix="" sidebarItems={items} sidebarPages={[]} {...props}>
            <GoToTrigger />
            <input aria-label="notes" />
            <Where />
          </GoToProvider>
        </ShortcutsProvider>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => {
  setShortcutDisabled(false)
  vi.restoreAllMocks()
})

describe("GoToProvider", () => {
  it("opens from g outside typing and from the header trigger, once", async () => {
    mount()
    fireEvent.keyDown(screen.getByLabelText("notes"), { key: "g" })
    expect(screen.queryByRole("dialog")).toBeNull()
    fireEvent.keyDown(document.body, { key: "g", repeat: true })
    expect(screen.queryByRole("dialog")).toBeNull()
    fireEvent.keyDown(document.body, { key: "g" })
    expect(await screen.findByRole("dialog", { name: "Go to…" })).toBeInTheDocument()
    expect(screen.getAllByRole("dialog")).toHaveLength(1)
    fireEvent.keyDown(document.activeElement ?? document.body, { key: "Escape" })
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    fireEvent.click(screen.getByTestId("go-to-trigger"))
    expect(await screen.findByRole("dialog")).toBeInTheDocument()
  })

  it("searches the pre-hiding sidebar definitions and navigates to the canonical route", async () => {
    mount()
    fireEvent.click(screen.getByTestId("go-to-trigger"))
    fireEvent.change(await screen.findByRole("combobox"), { target: { value: "secret" } })
    fireEvent.keyDown(screen.getByRole("combobox"), { key: "Enter" })
    await waitFor(() => expect(screen.getByTestId("where")).toHaveTextContent("/garden"))
    expect(screen.queryByRole("dialog")).toBeNull()
  })

  it("opens a new tab with the route prefix intact on Ctrl+Enter", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue(null)
    mount({ prefix: "/app-shell" }, "/app-shell/dashboard/jobs")
    fireEvent.click(screen.getByTestId("go-to-trigger"))
    fireEvent.change(await screen.findByRole("combobox"), { target: { value: "secret" } })
    fireEvent.keyDown(screen.getByRole("combobox"), { key: "Enter", ctrlKey: true })
    expect(open).toHaveBeenCalledWith("/app-shell/garden", "_blank", "noopener,noreferrer")
    expect(screen.getByTestId("where")).toHaveTextContent("/app-shell/dashboard/jobs")
  })

  it("installs nothing when signed out", () => {
    mount({ enabled: false })
    expect(screen.queryByTestId("go-to-trigger")).toBeNull()
    fireEvent.keyDown(document.body, { key: "g" })
    expect(screen.queryByRole("dialog")).toBeNull()
  })

  it("stops listening once the shortcut is turned off but keeps the trigger", async () => {
    mount()
    fireEvent.click(screen.getByTestId("go-to-trigger"))
    fireEvent.click(await screen.findByRole("button", { name: "Turn off G shortcut" }))
    fireEvent.keyDown(document.activeElement ?? document.body, { key: "Escape" })
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    fireEvent.keyDown(document.body, { key: "g" })
    expect(screen.queryByRole("dialog")).toBeNull()
    fireEvent.click(screen.getByTestId("go-to-trigger"))
    expect(await screen.findByRole("dialog")).toBeInTheDocument()
  })
})

describe("sidebar adapter", () => {
  const t = (key: string, options?: { defaultValue?: string }) => options?.defaultValue ?? key

  it("adapts plugin metadata, children and settings pages into targets", () => {
    const targets = sidebarTargets(
      [{ id: "monitors", label: "Monitors", to: "/monitors", icon: null }],
      [
        {
          id: "monitors",
          label: "Monitors",
          path: "/monitors",
          paths: ["/monitors"],
          order: 1,
          navigation: { aliasKeys: ["alias.k"], children: [{ id: "rules", labelKey: "Rules", path: "/monitors/rules", order: 1 }] }
        }
      ],
      t,
      "Workspace"
    )
    expect(targets.map((target) => [target.title, target.url, target.breadcrumbs])).toEqual([
      ["Monitors", "/monitors", ["Workspace"]],
      ["Rules", "/monitors/rules", ["Workspace", "Monitors"]]
    ])
    expect(targets[0].aliases).toEqual(["alias.k"])
    const settings = settingsPageTargets([{ id: "s", label: "Billing", path: "/settings/billing", paths: [], order: 1, section: "settings" }], t, "Settings")
    expect(settings[0]).toMatchObject({ url: "/settings/billing", breadcrumbs: ["Settings"] })
  })

  it("labels admin entries with their group", () => {
    const targets = adminTargets(
      {
        overviewItem: { id: "overview", label: "Overview", to: "/admin", paths: [], groupId: null, order: 0 },
        groups: [
          {
            group: { id: "operations", labelKey: "Operations", order: 1 },
            items: [{ id: "queue", label: "Queue", to: "/admin/queue", paths: [], groupId: "operations", order: 1 }]
          }
        ],
        ungroupedExtensions: []
      },
      (key) => key,
      "Admin"
    )
    expect(targets.map((target) => target.breadcrumbs)).toEqual([["Admin"], ["Admin", "Operations"]])
  })
})
