import { standardCategories, type Manifest, type Target, type Context } from "./types"

function key(...parts: Array<string | number>) {
  if (parts.some((part) => !/^[a-zA-Z0-9_.-]{1,80}$/.test(String(part)))) throw new Error("Invalid navigation identity")
  return parts.join(":")
}

export const keys = {
  page: (name: string, scope = "global") => key("page", name, scope),
  folder: (subject: string, id: string, scope = "global") => key("folder", subject, scope, "builtin", id),
  personalFolder: (subject: string, id: number, scope = "global") => key("folder", subject, scope, "personal", id),
  repository: (id: number) => key("repository", id),
  entity: (type: string, id: number | string) => key("entity", type, id),
  slug: (prefix: string, id: number) => key("slug", prefix.toUpperCase(), id)
}

export function tabs(manifest: Manifest) {
  return [...standardCategories.map((id, order) => ({ id, order, labelKey: `nav:go_to.${id}` })), ...manifest.tabs]
}

export type Catalog = (context: Context) => readonly Target[]

export function safePath(path: string) {
  return (
    typeof path === "string" &&
    path.length <= 1024 &&
    /^\/(?!\/|api(?:\/|$))[a-zA-Z0-9_./~-]*(?:\?[a-zA-Z0-9_=&.~-]+)?$/.test(path) &&
    !path.split(/[/?]/).some((segment) => segment === "." || segment === "..")
  )
}
