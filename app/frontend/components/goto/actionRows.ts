import { targetsFor } from "../../actions/client"
import type { Choice, Context, Row } from "../../actions/types"
import { identity } from "./ActionDetails"

export const tabs = ["all", "context", "global", "recent"] as const
export type Tab = (typeof tabs)[number]
export type Item = { id: string; row: Row; choice?: Choice; section: string; target: string }

export function contextual(row: Row) {
  return row.target !== "global" && row.target !== "explicit"
}

export function actionRows(rows: Row[], context: Context, recent: string[], query: string, t: (key: string) => string): Item[] {
  const recentIndex = (row: Row) => (row.disabled || row.target === "explicit" ? -1 : recent.indexOf(row.id))
  const order = (row: Row) => (recentIndex(row) >= 0 ? recentIndex(row) : contextual(row) ? 10 : row.target === "global" ? 11 : 12)
  const match = (row: Row) => Number(row.label.toLocaleLowerCase().includes(query.trim().toLocaleLowerCase()))
  let suggested = 0
  return [...rows]
    .sort((a, b) => match(b) - match(a) || order(a) - order(b))
    .map((row) => {
      const section = query.trim()
        ? "matches"
        : recentIndex(row) >= 0
          ? "recent"
          : contextual(row)
            ? suggested++ < 5
              ? "suggested"
              : "context"
            : row.target === "explicit"
              ? "target"
              : "global"
      const target = row.target === "global" ? t("workspace") : row.target === "explicit" ? t("target") : targetsFor(row, context).map(identity).join(", ")
      return { id: row.id, row, target, section }
    })
}
