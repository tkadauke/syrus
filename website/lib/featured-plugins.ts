import type { Locale } from "./locales"
import { pluginDirectoryEntries, type PluginDirectoryEntry } from "./plugins"

type FeaturedPluginCopy = {
  headline: string
  description: string
  detailLabel: string
  externalLink?: {
    label: string
    href: string
  }
}

export type FeaturedPluginConfig = {
  slug: string
  copy: Record<"en" | "de", FeaturedPluginCopy>
  presentation?: {
    badge?: string
  }
}

export type FeaturedPlugin = PluginDirectoryEntry & FeaturedPluginCopy & {
  presentation?: FeaturedPluginConfig["presentation"]
}

export const featuredPluginSectionCopy = {
  en: {
    eyebrow: "Featured plugins",
    title: "Bring the tools your agents need.",
    subtitle: "Extend Syrus with focused capabilities while keeping accounts, permissions, and execution under your control."
  },
  de: {
    eyebrow: "Ausgewählte Plugins",
    title: "Gib deinen Agenten die richtigen Werkzeuge.",
    subtitle: "Erweitere Syrus gezielt und behalte dabei Konten, Berechtigungen und Ausführung unter deiner Kontrolle."
  }
} as const

// This is the single editorial list for homepage showcases. Change the order or
// entries here, then rebuild and redeploy the static website.
export const featuredPluginConfig: readonly FeaturedPluginConfig[] = [
  {
    slug: "cognitum_memory",
    copy: {
      en: {
        headline: "Shared memory, governed by your team",
        description:
          "Connect your own Cognitum account to give coding agents matched, human-approved context across workflows and chats. Syrus brokers each user's connection and asks before a write; Cognitum remains the authority for what is approved and saved.",
        detailLabel: "Explore the Syrus plugin",
        externalLink: {
          label: "Visit Cognitum by LAM Lab",
          href: "https://www.lamlab.ai/cognitum"
        }
      },
      de: {
        headline: "Geteiltes Wissen, von deinem Team gesteuert",
        description:
          "Verbinde dein eigenes Cognitum-Konto, damit Coding-Agenten in Workflows und Chats passende, von Menschen freigegebene Zusammenhänge erhalten. Syrus vermittelt die Verbindung jedes Nutzers und fragt vor dem Schreiben nach; Cognitum entscheidet weiterhin, was freigegeben und gespeichert ist.",
        detailLabel: "Syrus-Plugin entdecken",
        externalLink: {
          label: "Cognitum von LAM Lab besuchen",
          href: "https://www.lamlab.ai/cognitum"
        }
      }
    },
    presentation: { badge: "Memory" }
  }
] as const

export function resolveFeaturedPlugins(
  config: readonly FeaturedPluginConfig[],
  catalog: readonly PluginDirectoryEntry[],
  locale: Locale
): FeaturedPlugin[] {
  if (locale !== "en" && locale !== "de") {
    throw new Error(`No featured-plugin copy for locale: ${locale}`)
  }

  const catalogBySlug = new Map(catalog.map((plugin) => [plugin.slug, plugin]))
  const seen = new Set<string>()

  return config.map((entry) => {
    if (seen.has(entry.slug)) throw new Error(`Duplicate featured plugin slug: ${entry.slug}`)
    seen.add(entry.slug)

    const plugin = catalogBySlug.get(entry.slug)
    if (!plugin) throw new Error(`Unknown featured plugin slug: ${entry.slug}`)

    return { ...plugin, ...entry.copy[locale], presentation: entry.presentation }
  })
}

export function featuredPluginsFor(locale: Locale): FeaturedPlugin[] {
  return resolveFeaturedPlugins(featuredPluginConfig, pluginDirectoryEntries(), locale)
}
