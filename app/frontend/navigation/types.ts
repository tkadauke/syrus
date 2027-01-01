export const standardCategories = ["all", "navigation", "epics", "jobs", "chats"] as const
export type Category = (typeof standardCategories)[number] | `${string}.${string}`
export type Tab = { id: Category; labelKey: string; order: number }
export type Descriptor = {
  id: string
  plugin: string
  categories: Category[]
  tab?: Tab
  order: number
  minQueryLength: number
  pattern?: string
  indexed?: boolean
  recordSelector?: { tab: string; param: string }
  resolveOnly?: boolean
  local?: boolean
  owns: string[]
  routes: string[]
  anchorParam?: string
  queryRoute?: string
  pageIds?: Record<string, string>
}
export type Manifest = { providers: Descriptor[]; tabs: Tab[]; scope: string }
export type Context = {
  category: Category
  page?: string
  repositoryId?: number
  limit: number
  signal: AbortSignal
}
export type Metadata = {
  aliases?: string[]
  description?: string
  icon?: string
  breadcrumbs?: string[]
  parentId?: string
  scope?: string
}
export type PageMetadata = {
  aliasKeys?: string[]
  descriptionKey?: string
  icon?: string
  children?: Array<{ id: string; labelKey: string; path: string; order: number } & Omit<PageMetadata, "children">>
}
export type Target = Metadata & {
  id: string
  owner: string
  title: string
  url: string
  category: Category
  slug?: string
  subtitle?: string
  excerpt?: string
  excerptParts?: { text: string; highlight: boolean }[]
  viewAll?: boolean
  matchKind?: "exact" | "prefix" | "fuzzy" | "content"
  status?: string
  repository?: string
  repositoryId?: number
  deepLink?: string
}
/** A provider-supplied link to its own advanced search for the same query. */
export type AdvancedLink = { url: string; title?: string }
export type Provider = {
  search(query: string, context: Context): Target[] | Promise<Target[]>
  resolve(ids: string[], context: Context): Target[] | Promise<Target[]>
  /** Optional: where the provider's own advanced search for this query lives. */
  advancedSearch?(query: string, context: Context): AdvancedLink | undefined | Promise<AdvancedLink | undefined>
}
export type Batch = { targets: Target[]; failed: boolean; source: string; advanced?: AdvancedLink }
