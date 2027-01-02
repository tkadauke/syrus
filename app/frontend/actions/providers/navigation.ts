import { destinations } from "../workspace/destinations"
import { shell } from "../workspace/shell"
import { cancelled, command, completed, handoff, label } from "../workspace/owner"
import type { Provider, Result, Invocation } from "../types"
import type { Target } from "../../navigation/types"
import { withRoutePrefix } from "../../lib/routing"

type UI = NonNullable<ReturnType<typeof destinations.get>>
const revision = (row: Target, ui: UI) => JSON.stringify([row.owner, row.url, ui.saved.list?.revision])
const starred = (row: Target, ui: UI) => ui.saved.list?.targets.some((item) => item.id === row.id)
const available = (key: string, row: Target, ui: UI) => {
  if (row.viewAll || row.id.startsWith("advanced:")) return false
  if (key === "add") return !!ui.saved.list && !ui.saved.error && !starred(row, ui)
  if (key === "remove" || key === "reorder") return !!starred(row, ui) && !ui.saved.error
  return true
}

export default {
  source: "browser",
  async lookup(key, query, context, signal) {
    const ui = destinations.get(context)
    if (!ui?.client || ui.client.isRejected()) return []
    const favorites: readonly Target[] = ui.saved.list?.targets ?? []
    const candidates =
      key === "remove" || key === "reorder"
        ? favorites
        : [...favorites, ...ui.pages, ...(await ui.client.search(query, { category: "all", limit: 40, signal }))]
    const unique = new Map<string, Target>()
    for (const row of candidates) {
      if (!available(key, row, ui) || unique.has(row.id)) continue
      if ((favorites.includes(row) || ui.pages.includes(row)) && ![row.title, row.slug, row.url].join(" ").toLowerCase().includes(query.toLowerCase())) continue
      unique.set(row.id, row)
    }
    return [...unique.values()].map((row) => ({
      type: "destination",
      id: row.id,
      revision: revision(row, ui),
      label: [row.title, row.slug ?? row.url].join(" · ")
    }))
  },
  commands(context) {
    const ui = destinations.get(context)
    const workspace = shell.get(context)
    if (!ui?.client || !workspace || ui.client.isRejected()) return []
    const { client, saved } = ui
    const edit = (id?: string) => {
      ui.edit(id)
      return handoff
    }
    const rows = [
      command(10, "favorites", "workspace", "star", "picker", () => edit(), {
        eligible: () => (saved.list?.targets.length ? true : label(saved.error ? "unavailable" : "emptyFavorites"))
      })
    ]
    const add = (id: number, key: string, run: (target: Target) => Result | Promise<Result>) => {
      const current = ui.current
      const picker = [15, 16].includes(id)
      const eligible = () => {
        if (key === "copy" && !navigator.clipboard?.writeText) return label("clipboardBlocked")
        if (key === "reorder" && (saved.list?.targets.length ?? 0) < 2) return label("moreFavorites")
        return true
      }
      const icon = id <= 15 ? "star" : id === 16 ? "key" : "navigate"
      const flow = picker ? "picker" : "direct"
      const execute = async (choice: { id: string; revision: string }, signal: AbortSignal) => {
        const [target] = await client.resolve([choice.id], { category: "all", limit: 1, signal })
        const live = destinations.get(context)
        if (
          !target ||
          target.id !== choice.id ||
          !live ||
          live.client !== client ||
          signal.aborted ||
          client.isRejected() ||
          revision(target, live) !== choice.revision ||
          !available(key, target, live)
        )
          return cancelled()
        return run(target)
      }
      const published = context.current
      const bound = published?.type === "destination"
      if (current && available(key, current, ui) && (!bound || (published.id === current.id && published.revision === current.owner))) {
        const choice = { id: current.id, revision: revision(current, ui) }
        // Other route owners can publish their own resource identity. The
        // resolved page remains bound to this route's lifetime in either case.
        rows.push(
          command(id, key + "Current", "navigation", icon, flow, ({ signal }) => execute(choice, signal), {
            target: bound ? "current" : "global",
            label: label(key),
            eligible,
            aliases: [current.title]
          })
        )
      }
      if (["remove", "reorder"].includes(key) && !saved.list?.targets.length) return
      if (id <= 15 && (!saved.list || saved.error)) return
      rows.push(command(id, key, "navigation", icon, flow, ({ targets, signal }: Invocation) => execute(targets[0], signal), { target: "explicit", eligible }))
    }
    add(13, "add", async (target) => ((await saved.toggle(target, false)) ? completed : cancelled()))
    add(14, "remove", async (target) => ((await saved.toggle(target, true)) ? completed : cancelled()))
    add(15, "reorder", (target) => edit(target.id))
    add(16, "preferences", () => {
      workspace.shortcuts()
      return handoff
    })
    add(17, "copy", async (target) => {
      await navigator.clipboard.writeText(new URL(withRoutePrefix(target.url, ui.prefix), window.location.origin).href)
      return { ...completed, message: label("copied") }
    })
    add(18, "newTab", (target) => {
      window.open(withRoutePrefix(target.url, ui.prefix), "_blank", "noopener,noreferrer")
      return completed
    })
    return rows
  }
} satisfies Provider
