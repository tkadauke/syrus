import React from "react"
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
    expect(() => resolveFeaturedPlugins([config("missing")], [], "en")).toThrow("Unknown featured plugin slug: missing")
    expect(() => resolveFeaturedPlugins([config("known"), config("known")], [catalogPlugin("known")], "en")).toThrow(
      "Duplicate featured plugin slug: known"
    )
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
    expect(featuredPluginConfig.map(({ slug }) => slug)).toEqual(["cognitum_memory"])
    const catalogEntry = pluginDirectoryEntries().find(({ slug }) => slug === "cognitum_memory")
    expect(featuredPluginsFor("en")[0]).toMatchObject({
      slug: "cognitum_memory",
      href: "/plugins/cognitum_memory",
      displayName: catalogEntry?.displayName,
      category: catalogEntry?.category,
      iconUrl: catalogEntry?.iconUrl
    })
  })
})

describe("FeaturedPlugins", () => {
  it("renders nothing for an empty editorial list", () => {
    expect(renderToStaticMarkup(<FeaturedPlugins plugins={[]} locale="en" />)).toBe("")
  })

  it("renders one featured entry with localized internal and canonical external links", () => {
    const plugins = resolveFeaturedPlugins(featuredPluginConfig, [catalogPlugin("cognitum_memory")], "de")
    const html = renderToStaticMarkup(<FeaturedPlugins plugins={plugins} locale="de" />)

    expect(html).toContain("Ausgewählte Plugins")
    expect(html).toContain("Geteiltes Wissen, von deinem Team gesteuert")
    expect(html).toContain('href="/de/plugins/cognitum_memory"')
    expect(html).toContain('href="https://www.lamlab.ai/cognitum"')
    expect(html).toContain('data-featured-plugin-count="1"')
    expect(html).toContain('class="md:col-span-2"')
  })

  it("renders multiple entries in a responsive one-to-two-column structure", () => {
    const plugins = resolveFeaturedPlugins([config("one"), config("two")], [catalogPlugin("one"), catalogPlugin("two")], "en")
    const html = renderToStaticMarkup(<FeaturedPlugins plugins={plugins} locale="en" />)

    expect(html).toContain("one headline")
    expect(html).toContain("two headline")
    expect(html).toContain('data-featured-plugin-count="2"')
    expect(html).toMatch(/class="[^"]*grid-cols-1[^"]*md:grid-cols-2[^"]*"/)
  })
})
