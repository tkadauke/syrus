import { patchJson } from "./client"

export type SidebarNavUpdate = { order?: string[]; hidden?: string[] }

export function updateSidebarNavOrder(update: string[] | SidebarNavUpdate) {
  const body = Array.isArray(update) ? { order: update } : update
  return patchJson<{ sidebar_nav_order: string[]; sidebar_nav_hidden: string[] }>("/api/v1/app/sidebar_nav_order", body)
}
