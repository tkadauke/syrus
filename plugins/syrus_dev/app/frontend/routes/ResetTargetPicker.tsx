import { useEffect, useId, useState } from "react"
import { useQuery } from "@tanstack/react-query"
import { Input } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { searchResetTargets, type PermissionResetScope, type ResetTarget } from "../api/adminPermissionFactoryReset"

type Props = {
  scope: PermissionResetScope
  selected: boolean
  onChange: (id: string) => void
}

export function ResetTargetPicker({ scope, selected, onChange }: Props) {
  const { t } = useT("syrus_dev")
  const id = useId()
  const [text, setText] = useState("")
  const [query, setQuery] = useState("")
  const [open, setOpen] = useState(false)
  const [active, setActive] = useState(-1)
  const term = open ? text.trim() : ""

  useEffect(() => {
    const timer = window.setTimeout(() => setQuery(term), 200)
    return () => window.clearTimeout(timer)
  }, [term])

  const ready = !!term && query === term
  const search = useQuery({
    queryKey: ["permission-reset-targets", scope, query],
    queryFn: ({ signal }) => searchResetTargets(scope, query, signal),
    enabled: ready,
    retry: false
  })
  const targets = ready ? (search.data?.targets ?? []) : []

  function select(target: ResetTarget) {
    setText(target.label)
    setOpen(false)
    onChange(target.id)
  }

  return (
    <div className="min-w-0">
      <label id={id + "-label"} htmlFor={id} className="block text-sm font-medium text-text-secondary">
        {t("permission_model.scope_id")}
      </label>
      <Input
        id={id}
        className="mt-1"
        role="combobox"
        autoComplete="off"
        maxLength={255}
        aria-autocomplete="list"
        aria-expanded={!!term}
        aria-controls={term ? id + "-list" : undefined}
        aria-activedescendant={targets[active] ? id + "-" + active : undefined}
        placeholder={t("permission_model.search")}
        value={text}
        onFocus={() => setOpen(!selected)}
        onBlur={() => setOpen(false)}
        onChange={(event) => {
          setText(event.target.value)
          setOpen(true)
          setActive(-1)
          onChange("")
        }}
        onKeyDown={(event) => {
          if (event.key === "Escape") setOpen(false)
          if (event.key === "Enter" && targets[active]) {
            event.preventDefault()
            select(targets[active])
          }
          if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            event.preventDefault()
            if (selected) return
            setOpen(true)
            const next = event.key === "ArrowDown" ? Math.min(active + 1, targets.length - 1) : Math.max(active - 1, 0)
            setActive(next)
            document.getElementById(id + "-" + next)?.scrollIntoView?.({ block: "nearest" })
          }
        }}
      />
      {term && (
        <div className="mt-1 rounded-md border border-border bg-surface text-sm">
          <ul id={id + "-list"} role="listbox" aria-labelledby={id + "-label"} className="max-h-56 overflow-auto">
            {targets.map((target, index) => (
              <li
                key={target.id}
                id={id + "-" + index}
                role="option"
                aria-selected={active === index}
                className="cursor-pointer break-words px-3 py-2 text-text-primary hover:bg-surface-muted aria-selected:bg-surface-muted"
                onMouseDown={(event) => event.preventDefault()}
                onClick={() => select(target)}
              >
                {target.label}
              </li>
            ))}
          </ul>
          {!targets.length && (
            <div className="px-3 py-2 text-text-secondary" role="status">
              {!ready || search.isPending
                ? t("permission_model.searching")
                : search.isError
                  ? t("permission_model.search_error")
                  : t("permission_model.no_matches")}
            </div>
          )}
        </div>
      )}
    </div>
  )
}
