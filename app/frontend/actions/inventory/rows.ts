import type { TFunction } from "i18next"
import { isFilterChip, topFilterChildren } from "../../components/filterBar/helpers"
import type { FilterTree } from "../../components/FilterBar"
import type { Row } from "../types"

export const columns = ["id", "group", "action", "context", "availability", "interaction", "owner"] as const
export const facets = ["group", "context", "interaction", "owner"] as const

export function describe(row: Row, t: TFunction<"nav">) {
  const owner = row.id.split(".")[0]
  const flow = row.flow === "form" ? "picker" : row.flow
  const cells = {
    id: row.inventory.map((id) => String(id).padStart(3, "0")).join(", "),
    group: row.group,
    action: row.label,
    context: t(`inventory.targets.${row.target}`),
    availability: row.disabled ?? row.availability ?? t("inventory.available"),
    interaction: t(`inventory.flows.${flow}`),
    owner: owner === "core" ? t("inventory.core") : owner
  }
  return {
    key: row.id,
    cells,
    blocked: !!row.disabled,
    detail: t(`inventory.details.${flow}`),
    bulk: row.target === "selection",
    search: [...Object.values(cells), ...row.aliases].join(" ").toLocaleLowerCase()
  }
}

export type Item = ReturnType<typeof describe>

export function reconcileFilters(tree: FilterTree, items: Item[]): FilterTree {
  const chips = topFilterChildren(tree)
  const and = chips.filter((chip) => {
    if (!isFilterChip(chip)) return false
    const field = facets.find((facet) => facet === chip.field)
    return !field || items.some((item) => item.cells[field] === chip.value)
  })
  return and.length === chips.length ? tree : { and }
}

export function matches(item: Item, tree: FilterTree) {
  return topFilterChildren(tree).every((chip) => {
    if (!isFilterChip(chip)) return false
    if (chip.field === "search")
      return String(chip.value)
        .toLocaleLowerCase()
        .split(/\s+/)
        .every((term) => item.search.includes(term))
    return item.cells[chip.field as (typeof facets)[number]] === chip.value
  })
}

function quote(value: string) {
  // Quoting alone does not stop spreadsheets from interpreting formulas.
  const prefix = /^[\t\r\n]|^[\s\p{Cc}\p{Cf}]*[=+@\-＝＋＠－]/u.test(value) ? "'" : ""
  return '"' + prefix + value.replaceAll('"', '""') + '"'
}

export function csv(items: Item[], t: TFunction<"nav">) {
  const header = columns.map((column) => t(`inventory.fields.${column}`))
  const rows = items.map((item) => columns.map((column) => item.cells[column]))
  return "\ufeff" + [header, ...rows].map((row) => row.map(quote).join(",")).join("\r\n")
}

export function download(items: Item[], t: TFunction<"nav">) {
  const link = document.createElement("a")
  link.href = URL.createObjectURL(new Blob([csv(items, t)], { type: "text/csv;charset=utf-8" }))
  link.download = "syrus-actions.csv"
  link.click()
  setTimeout(() => URL.revokeObjectURL(link.href), 5000)
}
