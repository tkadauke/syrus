import { render } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { SidebarPluginPage } from "../../api/sidebarPages"
import { LockIcon } from "./icons"
import { CORE_NAV_ITEMS, applySidebarNavHidden, applySidebarNavOrder, buildSidebarNavItems, sidebarNavItemActive } from "./sidebarNav"

const translate = (key: string, options?: { defaultValue?: string }) => options?.defaultValue ?? key

const baseContext = { featureFlags: { terminal: true }, teamUserCount: 2 }

describe("CORE_NAV_ITEMS", () => {
  it("covers the built-in nav entries, excluding the plugin-provided ones and setup", () => {
    const ids = CORE_NAV_ITEMS.map((item) => item.id)
    expect(ids).toEqual(expect.arrayContaining(["dashboard", "repositories"]))
    expect(ids.indexOf("dashboard")).toBeLessThan(ids.indexOf("repositories"))
    for (const id of ids) {
      expect(["setup", "spending", "spending.dashboard", "terminal"]).not.toContain(id)
    }
  })
})

describe("buildSidebarNavItems", () => {
  it("includes all core items in order when every visibility condition is met", () => {
    const items = buildSidebarNavItems(baseContext, [], translate)

    expect(items.map((item) => item.id)).toEqual(CORE_NAV_ITEMS.map((item) => item.id))
  })

  it("routes dashboard to the jobs board", () => {
    const items = buildSidebarNavItems(baseContext, [], translate)

    expect(items.find((item) => item.id === "dashboard")?.to).toBe("/dashboard/jobs")
  })

  it("appends enabled plugin-provided pages after the core items, preserving their given order", () => {
    const pluginPages: SidebarPluginPage[] = [
      {
        id: "spending.dashboard",
        label: "Spending",
        label_key: "spending:nav_spending",
        path: "/insights/spending",
        paths: ["/insights/spending"],
        order: 60,
        icon: "spending"
      },
      { id: "extra.page", label: "Extra", path: "/extra", paths: ["/extra"], order: 70 }
    ]

    const items = buildSidebarNavItems(baseContext, pluginPages, translate)

    const core = buildSidebarNavItems(baseContext, [], translate)
    expect(items.map((item) => item.id)).toEqual([...core.map((item) => item.id), ...pluginPages.map((page) => page.id)])
  })

  it("translates a plugin page's label_key, falling back to its raw label", () => {
    const pluginPages: SidebarPluginPage[] = [{ id: "extra.page", label: "Extra", label_key: "extra:nav_extra", path: "/extra", paths: ["/extra"], order: 70 }]

    const items = buildSidebarNavItems(baseContext, pluginPages, (key, options) =>
      key === "extra:nav_extra" ? "Extra Translated" : (options?.defaultValue ?? key)
    )

    expect(items.find((item) => item.id === "extra.page")?.label).toBe("Extra Translated")
  })

  it("uses the raw label when a plugin page has no label_key", () => {
    const pluginPages: SidebarPluginPage[] = [{ id: "extra.page", label: "Extra", path: "/extra", paths: ["/extra"], order: 70 }]

    const items = buildSidebarNavItems(baseContext, pluginPages, translate)

    expect(items.find((item) => item.id === "extra.page")?.label).toBe("Extra")
  })

  it("renders lock icons declared by credential-management plugin pages", () => {
    const pluginPages: SidebarPluginPage[] = [
      { id: "credential_store.credentials", label: "Credential Store", path: "/credential_store", paths: ["/credential_store"], order: 88, icon: "lock" }
    ]

    const items = buildSidebarNavItems(baseContext, pluginPages, translate)
    const { container } = render(<>{items.find((item) => item.id === "credential_store.credentials")?.icon}</>)

    const expected = render(<LockIcon />)
    expect(container).not.toBeEmptyDOMElement()
    expect(container.isEqualNode(expected.container)).toBe(true)
  })
})

describe("applySidebarNavOrder", () => {
  const items = [{ id: "dashboard" }, { id: "repositories" }, { id: "schedules" }, { id: "terminal" }, { id: "team" }]

  it("returns items unchanged when no order is saved", () => {
    expect(applySidebarNavOrder(items, []).map((item) => item.id)).toEqual(["dashboard", "repositories", "schedules", "terminal", "team"])
  })

  it("reorders items to match the saved order", () => {
    const order = ["team", "dashboard", "repositories", "schedules", "terminal"]

    expect(applySidebarNavOrder(items, order).map((item) => item.id)).toEqual(order)
  })

  it("appends items missing from the saved order at the end, preserving their relative order", () => {
    const order = ["terminal", "dashboard"]

    expect(applySidebarNavOrder(items, order).map((item) => item.id)).toEqual(["terminal", "dashboard", "repositories", "schedules", "team"])
  })

  it("ignores saved order entries whose item is no longer present", () => {
    const order = ["spending.dashboard", "team", "dashboard"]

    expect(applySidebarNavOrder(items, order).map((item) => item.id)).toEqual(["team", "dashboard", "repositories", "schedules", "terminal"])
  })

  it("appends a newly enabled plugin item at the end, not in the saved order", () => {
    const withPlugin = [...items, { id: "spending.dashboard" }]
    const order = ["team", "dashboard", "repositories", "schedules", "terminal"]

    expect(applySidebarNavOrder(withPlugin, order).map((item) => item.id)).toEqual([
      "team",
      "dashboard",
      "repositories",
      "schedules",
      "terminal",
      "spending.dashboard"
    ])
  })
})

describe("sidebarNavItemActive", () => {
  it("treats the dashboard root and any /dashboard path as active", () => {
    expect(sidebarNavItemActive({ id: "dashboard", to: "/dashboard/jobs" }, "/")).toBe(true)
    expect(sidebarNavItemActive({ id: "dashboard", to: "/dashboard/jobs" }, "/dashboard/epics")).toBe(true)
    expect(sidebarNavItemActive({ id: "dashboard", to: "/dashboard/jobs" }, "/repositories")).toBe(false)
  })

  it("treats any other item as active when the path starts with its target", () => {
    expect(sidebarNavItemActive({ id: "repositories", to: "/repositories" }, "/repositories/42")).toBe(true)
    expect(sidebarNavItemActive({ id: "repositories", to: "/repositories" }, "/schedules")).toBe(false)
  })
})

describe("applySidebarNavHidden", () => {
  const items = [{ id: "dashboard" }, { id: "repositories" }, { id: "terminal" }]

  it("removes hidden ids and ignores unknown ids", () => {
    expect(applySidebarNavHidden(items, ["terminal", "nope"]).map((i) => i.id)).toEqual(["dashboard", "repositories"])
  })

  it("never filters dashboard", () => {
    expect(applySidebarNavHidden(items, ["dashboard", "repositories"]).map((i) => i.id)).toEqual(["dashboard", "terminal"])
  })

  it("returns items unchanged when nothing is hidden", () => {
    expect(applySidebarNavHidden(items, [])).toEqual(items)
  })
})
