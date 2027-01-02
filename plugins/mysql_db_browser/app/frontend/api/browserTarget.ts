export type ReviewedProfile = { id: number; engine: "mysql" | "postgresql"; revision: string }
export type BrowserTarget = number | ReviewedProfile

export function profileId(target: BrowserTarget) {
  return typeof target === "number" ? target : target.id
}

export function schemaPath(target: BrowserTarget, suffix = "", search = new URLSearchParams()) {
  if (typeof target !== "number") {
    search.set("engine", target.engine)
    search.set("revision", target.revision)
  }
  return `/api/v1/app/admin/mysql_connections/${profileId(target)}/schema${suffix}${search.size ? "?" + search : ""}`
}
