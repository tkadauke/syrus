import { useId, useLayoutEffect, useMemo } from "react"
import { useActionContext, useActionPublisher } from "../../actions/ActionScope"
import type { Context, Target } from "../../actions/types"
import type { DashboardEpicItem, DashboardJobItem, DashboardPayload } from "../../api/dashboard"
import type { NavigateFunction } from "react-router-dom"
import type { QueryClient } from "@tanstack/react-query"

export type Review = { head_sha: string; review_revision: string; id: number; title: string; diff: string; job_path: string; repository: { slug: string } }
export type DashboardBinding = {
  payload: DashboardPayload
  pathname: string
  search: string
  navigate: NavigateFunction
  cache: QueryClient
  t: (key: string, options?: Record<string, unknown>) => string
  review: (reviews: Review[], signal: AbortSignal) => Promise<boolean>
}
type Table = { selected: (DashboardJobItem | DashboardEpicItem)[]; select: (all: boolean) => void; size: number }
const views = new Map<string, DashboardBinding>()
const tables = new Map<string, Table>()
let revision = 0

// Keep callbacks in the mounted owner. Only opaque identities travel through Actions.
function useBinding<T>(registry: Map<string, T>, value: T, signature: string) {
  const store = useActionContext()
  const id = useId()
  const key = useMemo(() => id + "-" + ++revision, [id, signature, store])
  useLayoutEffect(() => {
    if (!store) return
    registry.set(key, value)
    return () => {
      registry.delete(key)
    }
  }, [store, key, registry, value])
  return key
}

export function useDashboardBinding(binding: DashboardBinding) {
  const { payload: p, pathname, search } = binding
  const key = useBinding(
    views,
    binding,
    JSON.stringify([
      pathname,
      search,
      p.subject,
      p.view,
      p.preferences,
      p.filter,
      p.active_smart_folder_id,
      p.smart_folders.map((f) => [f.id, f.kind, f.name, f.position]),
      p.controls.columns,
      p.controls.owners,
      p.controls.sort_columns,
      p.controls.views,
      p.controls.priorities,
      p.active_smart_folder_filter,
      p.rows_current_for_search
    ])
  )
  useActionPublisher({ current: { type: "dashboard", id: p.subject, revision: key } })
}

export function useTableSelection(items: (DashboardJobItem | DashboardEpicItem)[], ids: Set<number>, setIds: (value: Set<number>) => void) {
  const selected = items.filter((row) => ids.has(row.id))
  const selection: Target[] = selected.map((row) => ({
    type: row.type,
    id: String(row.id),
    revision: (row.type === "job" && row.action_revision) || row.updated_at || "unknown"
  }))
  const key = useBinding(
    tables,
    { selected, size: items.length, select: (all) => setIds(new Set(all ? items.map((row) => row.id) : [])) },
    JSON.stringify([items.map((row) => row.id), selection])
  )
  useActionPublisher({ focus: { type: "dashboard_table", id: items[0]?.type ?? "empty", revision: key }, selection })
  return selected.map((row) => row.id)
}

export function dashboard(context: Context) {
  const view = context.current?.type === "dashboard" && views.get(context.current.revision)
  if (!view || view.pathname !== context.route || view.payload.subject !== context.current?.id || view.payload.rows_current_for_search === false) return
  return view
}

export function table(context: Context) {
  const focus = context.focus
  if (focus?.type !== "dashboard_table" || focus.id !== context.current?.id) return
  const table = tables.get(focus.revision)
  if (
    table &&
    table.selected.length === context.selection.length &&
    table.selected.every(
      (row, i) =>
        String(row.id) === context.selection[i].id &&
        row.type === context.selection[i].type &&
        (row.type !== "job" || row.action_revision === context.selection[i].revision)
    )
  )
    return table
}

export function hasJobSelection() {
  return Array.from(tables.values()).some((table) => table.selected.length >= 2 && table.selected[0].type === "job")
}
