import fs from "node:fs"
import path from "node:path"
import { renderMarkdown } from "./markdown"

export type PluginDoc = {
  slug: string
  name: string
  displayName: string
  category: string
  summary: string
  description: string
  href: string
  iconUrl: string
  sourceUrl: string
  documents: PluginDocument[]
}

export type PluginDocument = {
  slug: string
  title: string
  markdown: string
  html: string
  primary: boolean
}

export type PluginDirectoryEntry = Omit<PluginDoc, "documents">

const WEBSITE_ROOT = fs.existsSync(path.join(process.cwd(), "website", "lib", "plugins.ts"))
  ? path.join(process.cwd(), "website")
  : process.cwd()
const REPO_ROOT = path.resolve(WEBSITE_ROOT, "..")
const PLUGINS_ROOT = path.join(REPO_ROOT, "plugins")
const WEBSITE_PUBLIC_ROOT = path.join(WEBSITE_ROOT, "public")
const FALLBACK_ICON_URL = "/plugin-icons/spqr_eagle.svg"

function pluginDirs(): string[] {
  return fs
    .readdirSync(PLUGINS_ROOT, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => entry.name)
    .sort()
}

function readIfPresent(filePath: string): string | null {
  return fs.existsSync(filePath) ? fs.readFileSync(filePath, "utf8") : null
}

function firstMatch(raw: string, pattern: RegExp): string | null {
  const match = raw.match(pattern)
  return match ? match[1].trim() : null
}

export function metadataFromRegistration(pluginPath: string) {
  const registrationPath = walk(path.join(pluginPath, "lib"))
    .filter((file) => file.endsWith(".rb"))
    .sort()
    .find((file) => (readIfPresent(file) || "").includes("syrus_plugin"))
  const raw = registrationPath ? readIfPresent(registrationPath) || "" : ""

  return {
    displayName: registrationValue(raw, "display_name"),
    category: registrationValue(raw, "category"),
    iconUrl: registrationValue(raw, "icon_url")
  }
}

function registrationValue(raw: string, key: string): string | null {
  return firstMatch(raw, new RegExp(`\\b${key}(?:\\s+|:\\s*)["']([^"']+)["']`))
}

function metadataFromGemspec(pluginPath: string) {
  const gemspecPath = fs.readdirSync(pluginPath).find((file) => file.endsWith(".gemspec"))
  const raw = gemspecPath ? readIfPresent(path.join(pluginPath, gemspecPath)) || "" : ""

  return {
    name: firstMatch(raw, /spec\.name\s*=\s*["']([^"']+)["']/),
    summary: firstMatch(raw, /spec\.summary\s*=\s*["']([^"']+)["']/)
  }
}

function walk(dir: string): string[] {
  if (!fs.existsSync(dir)) return []

  return fs
    .readdirSync(dir, { withFileTypes: true })
    .flatMap((entry) => {
      const entryPath = path.join(dir, entry.name)
      if (entry.isDirectory()) return walk(entryPath)
      if (entry.isFile()) return [entryPath]
      return []
    })
    .sort()
}

function titleize(value: string): string {
  return value
    .replace(/^syrus[-_]/, "Syrus ")
    .split(/[-_]/)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ")
}

function parseDocument(raw: string, fallbackTitle: string) {
  const title = firstMatch(raw, /^#\s+(.+)$/m) || fallbackTitle
  const bodyWithoutTitle = raw.replace(/^#\s+.+\n+/, "").trimStart()
  const paragraphs: string[] = []

  for (const block of bodyWithoutTitle.split(/\n{2,}/)) {
    const trimmed = block.trim()
    if (!trimmed) continue
    if (trimmed.startsWith("#")) break
    if (/^[-*]\s+/m.test(trimmed) || /^\d+\.\s+/m.test(trimmed)) continue
    paragraphs.push(trimmed.replace(/\n/g, " "))
    if (paragraphs.length === 2) break
  }

  return {
    title,
    description: paragraphs.join("\n\n")
  }
}

export function pluginDocuments(pluginPath: string, pluginSlug: string): PluginDocument[] {
  const docsRoot = path.join(pluginPath, "docs", "syrus_docs")
  const paths = fs.existsSync(docsRoot)
    ? fs
        .readdirSync(docsRoot)
        .filter((file) => file.endsWith(".md"))
        .sort()
    : []

  if (paths.length === 0) {
    throw new Error(`Plugin ${pluginSlug} has no canonical documentation in docs/syrus_docs`)
  }

  const preferredName = `${pluginSlug}.md`
  const primaryName = paths.includes(preferredName) ? preferredName : paths[0]
  const orderedPaths = [primaryName, ...paths.filter((file) => file !== primaryName)]

  return orderedPaths.map((file, index) => {
    const markdown = fs.readFileSync(path.join(docsRoot, file), "utf8")
    const slug = path.basename(file, ".md")
    return {
      slug,
      title: parseDocument(markdown, titleize(slug)).title,
      markdown,
      html: renderMarkdown(markdown),
      primary: index === 0
    }
  })
}

function iconFor(slug: string, gemName: string | null, registrationIcon: string | null): string {
  const candidates = [
    registrationIcon,
    `/plugin-icons/${slug}.svg`,
    gemName ? `/plugin-icons/${gemName}.svg` : null,
    gemName ? `/plugin-icons/${gemName.replaceAll("_", "-")}.svg` : null
  ].filter(Boolean) as string[]

  return candidates.find((candidate) => fs.existsSync(path.join(WEBSITE_PUBLIC_ROOT, candidate))) || FALLBACK_ICON_URL
}

export function allPlugins(): PluginDoc[] {
  return pluginDirs().map((slug) => {
    const pluginPath = path.join(PLUGINS_ROOT, slug)
    const gemspec = metadataFromGemspec(pluginPath)
    const registration = metadataFromRegistration(pluginPath)
    const documents = pluginDocuments(pluginPath, slug)
    const primaryDocument = documents[0]
    const parsed = parseDocument(primaryDocument.markdown, registration.displayName || gemspec.name || titleize(slug))
    const displayName = registration.displayName || parsed.title || titleize(slug)
    const summary = gemspec.summary || parsed.description.split("\n\n")[0] || ""

    return {
      slug,
      name: gemspec.name || slug,
      displayName,
      category: registration.category || "uncategorized",
      summary,
      description: parsed.description || summary,
      href: `/plugins/${slug}`,
      iconUrl: iconFor(slug, gemspec.name, registration.iconUrl),
      sourceUrl: `https://github.com/tkadauke/syrus/tree/main/plugins/${slug}`,
      documents
    }
  })
}

export function pluginDirectoryEntries(): PluginDirectoryEntry[] {
  return allPlugins().map(({ documents: _documents, ...plugin }) => plugin)
}

export function findPlugin(slug: string): PluginDoc | null {
  return allPlugins().find((plugin) => plugin.slug === slug) || null
}

export function pluginStaticParams(): { slug: string }[] {
  return allPlugins().map((plugin) => ({ slug: plugin.slug }))
}
