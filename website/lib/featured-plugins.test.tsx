import React from "react"
import { within } from "@testing-library/react"
import { renderToStaticMarkup } from "react-dom/server"
import { describe, expect, it, vi } from "vitest"
import { FeaturedPlugins } from "../components/featured-plugins"
import {
  featuredPluginConfig,
  featuredPluginsFor,
  resolveFeaturedPlugins,
  type FeaturedPluginConfig
} from "./featured-plugins"
import { pluginDirectoryEntries, type PluginDirectoryEntry } from "./plugins"

// Root Vitest does not install the site’s Motion dependency.
vi.mock("../components/reveal", () => ({
  RevealGroup: ({ children, className }: React.PropsWithChildren<{ className?: string }>) => <div className={className}>{children}</div>,
  RevealItem: ({ children, className }: React.PropsWithChildren<{ className?: string }>) => <div className={className}>{children}</div>,
  Reveal: ({ children, className }: React.PropsWithChildren<{ className?: string }>) => <div className={className}>{children}</div>
}))

function catalogPlugin(slug: string, overrides: Partial<PluginDirectoryEntry> = {}): PluginDirectoryEntry {
  return {
    slug,
    name: `syrus_${slug}`,
    displayName: `${slug} catalog name`,
    category: "agent_capability",
    summary: `${slug} catalog summary`,
    description: `${slug} catalog description`,
    href: `/plugins/${slug}`,
    iconUrl: `/plugin-icons/${slug}.svg`,
    sourceUrl: `https://example.test/${slug}`,
    ...overrides
  }
}

function config(slug: string): FeaturedPluginConfig {
  return {
    slug,
    copy: {
      en: { headline: `${slug} headline`, description: `${slug} story`, detailLabel: `Open ${slug}` },
      de: { headline: `${slug} Überschrift`, description: `${slug} Geschichte`, detailLabel: `${slug} öffnen` }
    }
  }
}

describe("resolveFeaturedPlugins", () => {
  it("rejects unknown and duplicate canonical slugs", () => {
    const catalog = [catalogPlugin("known")]
    expect(resolveFeaturedPlugins([config("known")], catalog, "en")).toMatchObject([{ slug: "known" }])
    expect(() => resolveFeaturedPlugins([config("missing")], catalog, "en")).toThrow(Error)
    expect(() => resolveFeaturedPlugins([config("known"), config("known")], catalog, "en")).toThrow(Error)
  })

  it("keeps authoritative catalog metadata while adding localized showcase copy", () => {
    const catalogEntry = catalogPlugin("known", {
      displayName: "Catalog display name",
      category: "catalog_category",
      href: "/plugins/catalog-detail",
      iconUrl: "/plugin-icons/catalog.svg"
    })

    const [featured] = resolveFeaturedPlugins([config("known")], [catalogEntry], "de")

    expect(featured).toMatchObject({
      slug: "known",
      displayName: "Catalog display name",
      category: "catalog_category",
      href: "/plugins/catalog-detail",
      iconUrl: "/plugin-icons/catalog.svg",
      headline: "known Überschrift",
      detailLabel: "known öffnen"
    })
    expect(featured.summary).toBe(catalogEntry.summary)
  })

  it("resolves the configured Cognitum entry from the generated catalog", () => {
    const catalog = pluginDirectoryEntries()
    const featured = featuredPluginsFor("en")
    expect(featured.map(({ slug }) => slug)).toEqual(featuredPluginConfig.map(({ slug }) => slug))
    expect(featured).toContainEqual(expect.objectContaining({ slug: "cognitum_memory", href: "/plugins/cognitum_memory" }))
    for (const plugin of featured) {
      const entry = catalog.find(({ slug }) => slug === plugin.slug)
      expect(entry, plugin.slug).toBeDefined()
      const { displayName, category, href, iconUrl } = entry!
      expect(plugin).toMatchObject({ displayName, category, href, iconUrl })
    }
  })
})

describe("FeaturedPlugins", () => {
  it("renders nothing for an empty editorial list", () => {
    expect(renderToStaticMarkup(<FeaturedPlugins plugins={[]} locale="en" />)).toBe("")
  })

  it("renders one featured entry with localized internal and canonical external links", () => {
    const plugins = featuredPluginsFor("de").filter(({ slug }) => slug === "cognitum_memory")
    const html = renderToStaticMarkup(<FeaturedPlugins plugins={plugins} locale="de" />)

    const section = document.createElement("div")
    section.innerHTML = html
    const view = within(section)
    expect(view.getByText("Ausgewählte Plugins")).toBeDefined()
    expect(view.getByRole("heading", { name: "Geteiltes Wissen, von deinem Team gesteuert" })).toBeDefined()
    expect(view.getByRole("link", { name: plugins[0].detailLabel }).getAttribute("href")).toBe("/de/plugins/cognitum_memory")
    expect(view.getByRole("link", { name: plugins[0].externalLink!.label }).getAttribute("href")).toBe("https://www.lamlab.ai/cognitum")
    expect(html).toContain('data-featured-plugin-count="1"')
    expect(html).toMatch(/class="[^"]*\bmd:col-span-2\b[^"]*"/)
  })

  it("renders multiple entries in a responsive one-to-two-column structure", () => {
    const plugins = resolveFeaturedPlugins([config("one"), config("two")], [catalogPlugin("one"), catalogPlugin("two")], "en")
    const html = renderToStaticMarkup(<FeaturedPlugins plugins={plugins} locale="en" />)

    expect(html).toContain("one headline")
    expect(html).toContain("two headline")
    expect(html).toContain('data-featured-plugin-count="2"')
    const section = document.createElement("div")
    section.innerHTML = html
    expect(section.querySelector(".grid-cols-1.md\\:grid-cols-2")).not.toBeNull()
  })
})
