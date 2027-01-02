import { autoUpdate, flip, offset, shift, size, useFloating } from "@floating-ui/react"
import { useEffect, useId, useRef, useState, type ReactNode } from "react"
import { createPortal } from "react-dom"
import { Link, useLocation } from "react-router-dom"
import { useT } from "../../hooks/useT"
import { withRoutePrefix } from "../../lib/routing"
import { DocumentIcon, SearchIcon } from "../../routes/appChromeV2/icons"
import { CloseIcon } from "../CloseIcon"
import { Input } from "../Input"
import { surfaceClasses } from "../ui/Surface"
import { searchSettings, type SettingsPage } from "./search"

type Props = {
  pages: SettingsPage[]
  scope: SettingsPage["scope"]
  prefix: string
  label: string
  inline?: boolean
  children?: ReactNode
}

function highlight(text: string, query: string) {
  const start = text.toLocaleLowerCase().indexOf(query.toLocaleLowerCase())
  if (start < 0) return text
  const end = start + query.length
  return (
    <>
      {text.slice(0, start)}
      <mark className="bg-transparent font-bold text-brand-emphasis">{text.slice(start, end)}</mark>
      {text.slice(end)}
    </>
  )
}

export function SettingsSearch({ pages, scope, prefix, label, inline, children }: Props) {
  const { t } = useT("nav")
  const location = useLocation()
  const id = useId()
  const input = useRef<HTMLInputElement>(null)
  const root = useRef<HTMLDivElement>(null)
  const list = useRef<HTMLDivElement>(null)
  const [value, setValue] = useState("")
  const [index, setIndex] = useState(0)
  const query = value.trim()
  const hits = searchSettings(pages, scope, query)
  const active = hits[index] ? index : 0
  const { refs, floatingStyles } = useFloating({
    placement: "bottom-start",
    strategy: "fixed",
    whileElementsMounted: autoUpdate,
    middleware: [
      offset(6),
      flip(),
      shift({ padding: 8 }),
      size({
        padding: 8,
        apply({ elements, availableHeight }) {
          elements.floating.style.maxHeight = `${Math.max(0, availableHeight)}px`
        }
      })
    ]
  })

  function change(next: string) {
    setValue(next)
    setIndex(0)
    if (list.current) list.current.scrollTop = 0
  }

  useEffect(() => {
    if (!query) return
    function dismiss(event: Event) {
      if (root.current?.contains(event.target as Node) || refs.floating.current?.contains(event.target as Node)) return
      change("")
    }
    document.addEventListener("pointerdown", dismiss, true)
    document.addEventListener("focusin", dismiss)
    return () => {
      document.removeEventListener("pointerdown", dismiss, true)
      document.removeEventListener("focusin", dismiss)
    }
  }, [query, refs])

  const results = (
    <div
      ref={inline ? undefined : refs.setFloating}
      style={inline ? undefined : floatingStyles}
      className={inline ? "pb-2" : surfaceClasses("raised", "none", "z-50 hidden w-[360px] max-w-[calc(100vw-1rem)] flex-col overflow-hidden lg:flex")}
    >
      <div aria-label={label} id={id + "-list"} ref={list} role="listbox" className="max-h-[48vh] overflow-y-auto overscroll-contain p-1">
        {!hits.length && (
          <p role="status" className="p-3 text-sm text-text-secondary">
            {t("settings_search_no_results")}
          </p>
        )}
        {hits.map((hit, i) => {
          const path = withRoutePrefix(hit.to, prefix)
          const to =
            hit.parent && path === location.pathname + "#" + hit.id ? { pathname: location.pathname, search: location.search, hash: "#" + hit.id } : path
          return (
            <Link
              key={hit.to}
              aria-label={[hit.label, hit.parent ? t("settings_search_field") : t("settings_search_page"), hit.parent, hit.alias].filter(Boolean).join(" ")}
              id={id + "-" + i}
              role="option"
              aria-selected={active === i}
              tabIndex={-1}
              to={to}
              className={`flex items-center gap-2.5 rounded px-2.5 py-2 text-sm break-words ${active === i ? "bg-brand/10 text-brand-emphasis" : "text-text-primary"}`}
              onPointerMove={(event) => {
                if (event.pointerType === "mouse") setIndex(i)
              }}
              onClick={() => {
                change("")
                input.current?.blur()
              }}
            >
              {hit.parent ? (
                <svg aria-hidden="true" className="h-4 w-4 shrink-0" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth="1.6">
                  <path d="M3 7h4m4 0h10M3 17h10m4 0h4" />
                  <circle cx="9" cy="7" r="2" />
                  <circle cx="15" cy="17" r="2" />
                </svg>
              ) : (
                <DocumentIcon />
              )}
              <span className="min-w-0 [overflow-wrap:anywhere]">
                {highlight(hit.label, query)}
                <span className="block text-xs text-text-secondary">
                  {hit.parent ?? t("settings_search_page")}
                  {hit.alias && <> · {highlight(hit.alias, query)}</>}
                </span>
              </span>
            </Link>
          )
        })}
      </div>
      {!inline && (
        <div className="flex flex-wrap gap-x-4 gap-y-1 border-t border-border px-3 py-2 text-xs text-text-secondary">
          <span>
            <kbd className="rounded border border-border px-1">↑</kbd> <kbd className="rounded border border-border px-1">↓</kbd>{" "}
            {t("settings_search_navigate")}
          </span>
          <span>
            <kbd className="rounded border border-border px-1">↵</kbd> {t("settings_search_open")}
          </span>
          <span>
            <kbd className="rounded border border-border px-1">{t("settings_search_escape_key")}</kbd> {t("settings_search_clear")}
          </span>
        </div>
      )}
    </div>
  )

  return (
    <>
      <div ref={root} className={inline ? "px-4 pt-2" : "mb-3 px-1"}>
        <div ref={refs.setReference} className={inline ? "relative mx-1 mb-2" : "relative"}>
          <SearchIcon />
          <Input
            ref={input}
            id={id}
            role="combobox"
            aria-label={label}
            aria-expanded={!!query}
            aria-autocomplete="list"
            aria-controls={query ? id + "-list" : undefined}
            aria-activedescendant={hits.length ? id + "-" + active : undefined}
            autoComplete="off"
            placeholder={t("settings_search_placeholder")}
            className="h-9 pl-8 pr-8 text-sm"
            value={value}
            onChange={(event) => change(event.target.value)}
            onKeyDown={(event) => {
              if (!value || event.nativeEvent.isComposing) return
              if (event.key === "Escape") {
                event.preventDefault()
                event.stopPropagation()
                change("")
              } else if (event.key === "Tab") {
                change("")
              } else if (hits.length && event.key === "Enter") {
                event.preventDefault()
                list.current?.querySelector<HTMLElement>('[aria-selected="true"]')?.click()
              } else if (hits.length && (event.key === "ArrowDown" || event.key === "ArrowUp")) {
                event.preventDefault()
                const next = (active + (event.key === "ArrowDown" ? 1 : -1) + hits.length) % hits.length
                setIndex(next)
                list.current?.children[next]?.scrollIntoView?.({ block: "nearest" })
              }
            }}
          />
          {value && (
            <button
              type="button"
              aria-label={t("settings_search_clear")}
              className="absolute inset-y-0 right-0 flex w-8 items-center justify-center text-text-muted"
              onClick={() => {
                change("")
                input.current?.focus()
              }}
            >
              <CloseIcon />
            </button>
          )}
        </div>
        {query && (inline ? results : createPortal(results, document.body))}
      </div>
      {(!inline || !query) && children}
    </>
  )
}
