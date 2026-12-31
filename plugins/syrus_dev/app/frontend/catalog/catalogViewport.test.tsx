import { render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it } from "vitest"
import { CATALOG_VIEWPORT_PRESETS, CatalogViewportSwitcher, viewportLink, viewportPresetFromSearch } from "./catalogViewport"

describe("viewportPresetFromSearch", () => {
  it("defaults to desktop when no viewport param is present", () => {
    expect(viewportPresetFromSearch("").id).toBe("desktop")
  })

  it("defaults to the phone preview when the catalog itself is opened on a phone", () => {
    expect(viewportPresetFromSearch("", 390).id).toBe("phone")
  })

  it("resolves a recognized viewport param", () => {
    expect(viewportPresetFromSearch("?viewport=wide").id).toBe("wide")
  })

  it("falls back to desktop for an unrecognized viewport param", () => {
    expect(viewportPresetFromSearch("?viewport=huge").id).toBe("desktop")
  })
})

describe("viewportLink", () => {
  it("sets the viewport param while preserving other params", () => {
    const url = new URL(viewportLink("/admin/things", "?tool_name=Bash", "phone"), window.location.origin)
    expect(url.pathname).toBe("/admin/things")
    expect(Object.fromEntries(url.searchParams)).toEqual({ tool_name: "Bash", viewport: "phone" })
  })
})

describe("CatalogViewportSwitcher", () => {
  function renderSwitcher(search: string) {
    return render(
      <MemoryRouter>
        <CatalogViewportSwitcher
          ariaLabel="Preview viewport"
          labelFor={(preset) => `${preset.id} (${preset.width}px)`}
          pathname="/admin/things"
          search={search}
          selected={viewportPresetFromSearch(search).id}
        />
      </MemoryRouter>
    )
  }

  it("renders every preset as a tab and marks the selected one", () => {
    renderSwitcher("?viewport=phone")

    const switcher = screen.getByRole("tablist", { name: "Preview viewport" })
    for (const { id, width } of CATALOG_VIEWPORT_PRESETS) {
      expect(within(switcher).getByRole("tab", { name: `${id} (${width}px)`, selected: id === "phone" })).toBeInTheDocument()
    }
    expect(within(switcher).getByRole("tab", { name: "phone (390px)", selected: true })).toBeInTheDocument()
    expect(within(switcher).getByRole("tab", { name: "desktop (1280px)", selected: false })).toBeInTheDocument()
  })

  it("links each preset to a URL carrying its own viewport param plus the existing search", () => {
    renderSwitcher("?tool_name=Bash")

    for (const { id, width } of CATALOG_VIEWPORT_PRESETS) {
      const tab = screen.getByRole("tab", { name: `${id} (${width}px)` })
      const url = new URL(tab.getAttribute("href")!, window.location.origin)
      expect(url.searchParams.get("tool_name")).toBe("Bash")
      expect(url.searchParams.get("viewport")).toBe(id)
    }
  })
})
