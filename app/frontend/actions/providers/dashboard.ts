import { adapter, type Command, type Context, type Provider, type Result } from "../types"
import { actionIcon } from "../../routes/dashboard/actionIcons"
import { updateDashboardPreferences, type DashboardPreferencesInput } from "../../api/dashboard"
import { createSmartFolder, deleteSmartFolder, updateSmartFolder } from "../../api/smartFolders"
import { encodeFilterTree, filterTreeFromPayload, topFilterChildren } from "../../components/filterBar/helpers"
import { smartFolderFilterLinkBuilder } from "../../components/SmartFolderFilterBar"
import { dashboard, table, type DashboardBinding } from "../../routes/dashboard/actionBindings"
import { dashboardColumnLabel, dashboardLinkFromSearch } from "../../routes/dashboard/helpers"

export const filterKeys = ["state", "repository_id", "kind", "trigger_kind", "job_id", "attention", "start_blocked", "tag_ids", "pr", "age"]
const clearLegacy = Object.fromEntries(filterKeys.map((key) => [key, null]))
export const groupKeys = ["none", "repository", "priority", "state"]
export function sortOptions({ payload: p, t }: DashboardBinding) {
  const landing = p.smart_folders.some((f) => f.id === p.active_smart_folder_id && f.attention_preset === "landing_queue")
  return p.controls.sort_columns
    .filter((key) => key !== "landing_queue_position" || landing)
    .flatMap((key) =>
      p.controls.sort_directions.map((direction) => [key + "." + direction, dashboardColumnLabel(p.subject, key, t) + " " + (direction === "asc" ? "↑" : "↓")])
    )
}
function commands(context: Context): Command[] {
  const view = dashboard(context)
  if (!view) return []
  const { payload: p, t, pathname, search, navigate, cache } = view
  const rows = table(context)
  const list = p.view === "list"
  const requestedFolder = new URLSearchParams(search).get("smart_folder_id")
  const folder = p.smart_folders.find(
    (f) => f.id === p.active_smart_folder_id && f.kind === "user_defined" && (!requestedFolder || String(f.id) === requestedFolder)
  )
  const tree = filterTreeFromPayload(p.filter)
  const filtered = topFilterChildren(tree).length > 0
  const link = (updates: Record<string, string | number | null>) => dashboardLinkFromSearch(pathname, search, updates)
  const refresh = async () => {
    await cache.invalidateQueries({ queryKey: ["dashboard"] })
  }
  const preferences = async (input: Omit<DashboardPreferencesInput, "subject">) => {
    await updateDashboardPreferences({ subject: p.subject, ...input })
    await refresh()
  }
  const changeView = async (next: string) => {
    await updateDashboardPreferences({ subject: p.subject, active_smart_folder_id: p.active_smart_folder_id, view: next })
    await navigate(link({ view: next, page: null }))
    await refresh()
  }
  const optional = p.controls.columns.optional.map((col) => col.key)
  const command = (
    id: number,
    key: string,
    enabled: boolean,
    run: (value: string) => unknown,
    flow: "direct" | "form" | "picker" | "confirmation" = "direct"
  ): Command => ({
    key,
    inventory: [id],
    label: t("actions." + key),
    group: t("actions.view"),
    aliases: [],
    icon: actionIcon(key),
    target: "current",
    flow,
    eligible: (ctx) =>
      enabled &&
      !!dashboard(ctx) &&
      ctx.current?.revision === context.current?.revision &&
      (!rows || (!!table(ctx) && ctx.focus?.revision === context.focus?.revision)),
    prepare: adapter(
      (input) => {
        if (flow === "form" || flow === "picker") {
          if (typeof input !== "string" || !input.trim()) throw new TypeError(t("actions.invalid"))
          return input.trim()
        }
        return ""
      },
      async (_, value): Promise<Result> => {
        await run(value)
        return { status: "completed" }
      }
    )
  })
  const folderChanged = async (id: number | null) => {
    await navigate(link({ ...clearLegacy, q: null, page: null, smart_folder_id: id, view: p.view }))
    await Promise.all([refresh(), cache.invalidateQueries({ queryKey: ["sidebar", "smart_folders"] })])
  }
  return [
    command(19, "kanban", p.view !== "kanban" && p.controls.views.includes("kanban"), () => changeView("kanban")),
    command(20, "table", !list && p.controls.views.includes("list"), () => changeView("list")),
    command(
      21,
      "group",
      list && p.subject === "job" && p.preferences.sort.column !== "landing_queue_position",
      (value) => {
        if (!groupKeys.includes(value)) throw new TypeError(t("actions.invalid"))
        return navigate(link({ group_by: value === "none" ? null : value, page: null }))
      },
      "picker"
    ),
    command(
      22,
      "sort",
      list && p.controls.sort_columns.length > 0,
      async (value) => {
        if (!sortOptions(view).some(([option]) => option === value)) throw new TypeError(t("actions.invalid"))
        const [sort_column, sort_direction] = value.split(".")
        await preferences({ sort_column, sort_direction, active_smart_folder_id: p.active_smart_folder_id })
        const destination = link({
          sort_column: null,
          sort_direction: null,
          page: null,
          group_by: sort_column === "landing_queue_position" ? null : new URLSearchParams(search).get("group_by")
        })
        if (destination !== pathname + search) await navigate(destination)
      },
      "picker"
    ),
    command(
      23,
      "columns",
      list && optional.length > 0,
      (value) => {
        const columns: unknown = JSON.parse(value)
        if (!Array.isArray(columns) || new Set(columns).size !== columns.length || !columns.every((key) => optional.includes(key)))
          throw new TypeError(t("actions.invalid"))
        return preferences({ visible_columns: columns })
      },
      "form"
    ),
    command(24, "reset_columns", list && optional.length > 0, () =>
      preferences({ visible_columns: optional.filter((key) => p.preferences.visible_columns.includes(key)) })
    ),
    command(25, "refresh", true, refresh),
    command(26, "select_all", !!rows?.size && rows.selected.length < rows.size, () => rows?.select(true)),
    command(27, "clear_selection", !!rows?.selected.length, () => rows?.select(false)),
    command(28, "copy_link", true, () =>
      navigator.clipboard.writeText(
        new URL(
          link({
            ...clearLegacy,
            q: encodeFilterTree(tree),
            view: p.view,
            smart_folder_id: p.active_smart_folder_id,
            scope: p.preferences.ownership_scope,
            owner_id: p.preferences.owner_id,
            sort_column: p.preferences.sort.column,
            sort_direction: p.preferences.sort.direction
          }),
          window.location.origin
        ).href
      )
    ),
    command(29, "clear_filters", filtered, () =>
      navigate(
        smartFolderFilterLinkBuilder({
          activeSmartFolderId: p.active_smart_folder_id,
          buildLink: dashboardLinkFromSearch,
          filter: p.filter,
          filterSchema: p.controls.filter_schema,
          smartFolders: p.smart_folders
        })(pathname, search, { ...clearLegacy, q: null, page: null })
      )
    ),
    command(
      30,
      "save_folder",
      filtered,
      async (name) => {
        const result = await createSmartFolder({ name, subjectType: p.subject, filter: tree })
        if (result.smart_folder) await folderChanged(result.smart_folder.id)
      },
      "form"
    ),
    command(
      31,
      "edit_folder",
      !!folder,
      async (name) => {
        if (!folder) return
        await updateSmartFolder(folder.id, { name, position: folder.position, filter: filtered ? tree : undefined })
        await folderChanged(folder.id)
      },
      "form"
    ),
    command(
      32,
      "delete_folder",
      !!folder,
      async () => {
        if (!folder) return
        await deleteSmartFolder(folder.id)
        await folderChanged(null)
      },
      "confirmation"
    )
  ]
}
export default { source: "browser", commands } satisfies Provider
