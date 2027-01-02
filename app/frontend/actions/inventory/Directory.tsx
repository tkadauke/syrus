import { useLayoutEffect, useMemo, useRef, useState } from "react"
import { Button } from "../../components/Button"
import { CloseIcon } from "../../components/CloseIcon"
import { FilterBar, type FilterTree } from "../../components/FilterBar"
import { Modal } from "../../components/Modal"
import { ShortcutLayer } from "../../contexts/ShortcutsContext"
import { useT } from "../../hooks/useT"
import { ActionClient } from "../client"
import type { ActionContext } from "../context"
import type { Row } from "../types"
import { describe, download, facets, matches, reconcileFilters, type Item } from "./rows"

function useInventory(store: ActionContext) {
  const [rows, setRows] = useState<Row[] | null>(null)
  useLayoutEffect(() => {
    const client = new ActionClient(store, { stale: refresh })
    let pending: AbortController
    function refresh() {
      pending?.abort()
      const request = new AbortController()
      pending = request
      setRows(null)
      void client.inventory(request.signal).then((next) => {
        if (!request.signal.aborted) setRows(next)
      })
    }
    refresh()
    window.addEventListener("focus", refresh)
    return () => {
      window.removeEventListener("focus", refresh)
      pending.abort()
      client.dispose()
    }
  }, [store])
  return rows
}

const grid =
  "grid w-full items-center gap-1 px-3 py-3.5 text-left text-[13px] grid-cols-[minmax(0,1fr)_auto] md:grid-cols-[6fr_27fr_29fr_17fr_17fr] md:gap-3 md:px-4"

function InventoryRow({ item }: { item: Item }) {
  const { t } = useT("nav")
  const [open, setOpen] = useState(false)
  const { cells } = item
  return (
    <div className="border-t border-border [overflow-wrap:anywhere]">
      <button
        type="button"
        className={grid + " bg-surface hover:bg-surface-raised focus-visible:outline-brand"}
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        <span className="hidden text-xs text-text-muted md:block">{cells.id}</span>
        <span>
          <span className="block text-xs text-text-muted">{cells.group}</span>
          <strong>{cells.action}</strong>
        </span>
        <span className="col-span-full row-start-2 md:col-auto md:row-auto">
          <span className="block text-xs text-text-muted">{cells.context}</span>
          <span className={item.blocked ? "text-danger" : ""}>{cells.availability}</span>
        </span>
        <span className="row-start-3 text-brand md:row-auto">{cells.interaction}</span>
        <span className="col-start-2 row-start-1 max-w-32 justify-self-start md:col-auto md:row-auto md:max-w-full">
          <span className="inline-block rounded-md bg-brand/10 px-2 py-1 text-xs text-brand-emphasis">{cells.owner}</span>
        </span>
      </button>
      {open && (
        <div className="space-y-3 bg-brand/10 p-4">
          <strong className="block">
            {cells.group} · {cells.action}
          </strong>
          <p>
            {item.detail} {item.bulk && t("inventory.bulk")}
          </p>
          <p className="text-text-secondary">
            {cells.id && <span className="md:hidden">{cells.id} · </span>}
            {t("inventory.fields.owner")} · {cells.owner}
          </p>
        </div>
      )}
    </div>
  )
}

export default function Directory({ store, onClose }: { store: ActionContext; onClose: () => void }) {
  const { t } = useT("nav")
  const input = useRef<HTMLInputElement>(null)
  const rows = useInventory(store)
  const items = useMemo(
    () =>
      (rows ?? [])
        .map((row) => describe(row, t))
        .sort((a, b) => a.cells.id.localeCompare(b.cells.id, undefined, { numeric: true }) || a.cells.action.localeCompare(b.cells.action)),
    [rows, t]
  )
  const [filter, setFilter] = useState<FilterTree>({})
  useLayoutEffect(() => {
    // A pending refresh has no options yet. Only a completed result can remove a selection.
    if (rows !== null) setFilter((current) => reconcileFilters(current, items))
  }, [rows, items])
  const options = (field: (typeof facets)[number]) => [...new Set(items.map((item) => item.cells[field]))].sort().map((value) => ({ value, label: value }))
  const schema = [
    { field: "search", label: t("inventory.search"), placeholder: t("inventory.placeholder"), bucket: "text", operators: ["contains"], free_text_search: true },
    ...facets.map((field) => ({
      field,
      label: t(`inventory.fields.${field}`),
      placeholder: t(`inventory.all.${field}`),
      bucket: "enum",
      operators: ["eq"],
      values: options(field)
    }))
  ]
  const visible = items.filter((item) => matches(item, filter))
  return (
    <ShortcutLayer>
      <Modal
        open
        label={t("inventory.title")}
        onClose={onClose}
        initialFocusRef={input}
        backdropClassName="fixed inset-0 z-[100] bg-surface-raised"
        className="h-full overflow-y-auto overscroll-contain text-sm text-text-primary"
      >
        <div className="mx-auto max-w-[1240px] p-4 md:px-[4%] md:py-7">
          <header className="flex flex-wrap items-center justify-between gap-2">
            <strong>
              {t("common:app_name")}　/　{t("inventory.actions")}
            </strong>
            <div className="flex items-center gap-2">
              <Button disabled={!visible.length} onClick={() => download(visible, t)}>
                {t("inventory.export")} ↓
              </Button>
              <Button variant="secondary" size="icon" aria-label={t("inventory.close")} onClick={onClose}>
                <CloseIcon />
              </Button>
            </div>
          </header>
          <h1 className="mt-6 text-2xl font-bold tracking-tight md:text-3xl">{t("inventory.title")}</h1>
          <p className="mt-3 text-text-secondary">
            {rows ? t("inventory.summary", { total: items.length, groups: options("group").length }) : t("common:loading")}
          </p>
          <p className="mt-4 text-xs text-text-muted">{t("inventory.hint")}</p>
          <details className="mt-3">
            <summary className="cursor-pointer text-brand">{t("inventory.rules")}</summary>
            <p className="mt-2">{t("inventory.scope")}</p>
          </details>
          <FilterBar
            fixed
            className="mt-5 grid grid-cols-2 gap-2 lg:grid-cols-[minmax(0,3fr)_1.3fr_1fr_1.3fr_1fr_auto]"
            filter={filter}
            onChange={setFilter}
            filterSchema={schema}
            inputRef={input}
            resetLabel={t("inventory.reset")}
          />
          <p aria-live="polite" className="my-3 text-xs text-text-muted">
            {rows && t("inventory.count", { shown: visible.length, total: items.length })}
          </p>
          <div className="rounded-lg border border-border" key={JSON.stringify(filter)}>
            <div className={grid + " hidden font-semibold md:grid"}>
              {(["id", "command", "when", "interaction", "owner"] as const).map((key) => (
                <span key={key}>{t(`inventory.fields.${key}`)}</span>
              ))}
            </div>
            {visible.map((item) => (
              <InventoryRow key={item.key} item={item} />
            ))}
            {rows && !visible.length && (
              <div className="space-x-2 bg-surface p-6 text-center">
                {t("inventory.empty")}{" "}
                <Button variant="secondary" onClick={() => setFilter({})}>
                  {t("inventory.clear")}
                </Button>
              </div>
            )}
          </div>
        </div>
      </Modal>
    </ShortcutLayer>
  )
}
