import type { SettingsPage } from "./search"
import { createContext, useContext, useEffect, useMemo, useRef } from "react"
import { useLocation } from "react-router-dom"

// Mount with the loaded form. Only registered controls may be targeted by a URL.
export function useSettingDestination(fields: readonly { id: string }[]) {
  const { hash, key } = useLocation()
  const id = fields.find((item) => hash === `#${item.id}`)?.id
  useEffect(() => {
    if (!id) return
    const control = document.getElementById(id)
    const row = control?.parentElement
    if (!control || !row || control.closest("[hidden], [inert]")) return
    return reveal(row)
  }, [id, key])
}

export const AdminDestination = createContext<{ id: string; key: string } | null>(null)
export const useAdminSetting = () => useContext(AdminDestination)

// Scope dynamic destinations to the visible navigation and the exact route.
// Lazy routes and dependent controls can mount after the navigation commits.
export function useAdminDestination(pages: SettingsPage[], path: string) {
  return useSettingsDestination(
    pages.filter((page) => page.id !== "settings" && page.id !== "retention_settings"),
    path,
    "admin"
  )
}

export const UserDestination = createContext<{ id: string; key: string } | null>(null)
export const useUserSetting = () => useContext(UserDestination)

// Called by the modal owner. Its effect runs after the child Modal has set
// initial focus, including when a lazy route mounts between animation frames.
export function useUserSettingPortal<T extends HTMLElement>(open: boolean) {
  const target = useUserSetting()
  const portal = useRef<T>(null)
  useEffect(() => {
    if (!open || !target || !portal.current) return
    const row = Array.from(portal.current.querySelectorAll<HTMLElement>("[data-setting]")).find((node) => node.dataset.setting === target.id)
    if (row) return reveal(row)
  }, [open, target])
  return portal
}

export function useSettingsDestination(pages: SettingsPage[], path: string, scope: SettingsPage["scope"] = "user") {
  const content = useRef<HTMLDivElement>(null)
  const { hash, key, search } = useLocation()
  const page =
    hash &&
    pages.find(
      (page) =>
        page.scope === scope &&
        page.fields?.some((field) => {
          const to = field.to ?? page.to
          return hash === "#" + field.id && (to === path || to === path + search)
        })
    )
  const id = page ? hash.slice(1) : null
  const target = useMemo(() => (id ? { id, key } : null), [id, key])
  useEffect(() => {
    const root = content.current
    if (!root || !target) return
    let cleanup: (() => void) | undefined
    const find = () => {
      const portal =
        scope === "admin"
          ? Array.from(document.querySelectorAll<HTMLElement>("[data-setting-portal]")).find((node) => node.dataset.settingPortal === target.id)
          : undefined
      const row = Array.from((portal ?? root).querySelectorAll<HTMLElement>("[data-setting]")).find((node) => node.dataset.setting === target.id)
      if (!row || row.closest("[hidden], [inert]")) return
      observer.disconnect()
      cleanup = reveal(row.closest("label") ?? row)
    }
    const observer = new MutationObserver(find)
    if (scope === "admin") observer.observe(document.body, { childList: true })
    observer.observe(root, { childList: true, subtree: true, attributes: true, attributeFilter: ["hidden", "data-setting"] })
    find()
    return () => {
      observer.disconnect()
      cleanup?.()
    }
  }, [target, scope])
  return { content, target }
}

function reveal(row: HTMLElement) {
  for (let section = row.closest("details"); section; section = section.parentElement?.closest("details") ?? null) {
    section.open = true
  }

  // Focusing the row keeps typing and wheel events away from numeric inputs.
  const previous = row.getAttribute("tabindex")
  if (previous === null && row.tabIndex < 0) row.tabIndex = -1
  row.focus({ preventScroll: true })
  const reduced = window.matchMedia?.("(prefers-reduced-motion: reduce)").matches
  row.scrollIntoView?.({ block: "center", behavior: reduced ? "instant" : "smooth" })
  const tint = "color-mix(in srgb, var(--color-brand) 10%, transparent)"
  const animation = row.animate?.(
    [
      { backgroundColor: tint, boxShadow: `0 0 0 6px ${tint}, 0 0 0 7px var(--color-brand)`, borderRadius: "4px" },
      { backgroundColor: "transparent", boxShadow: "none", borderRadius: "4px" }
    ],
    { duration: 3000, easing: reduced ? "steps(1, end)" : "ease-out" }
  )
  return () => {
    animation?.cancel()
    if (previous === null) row.removeAttribute("tabindex")
    else row.setAttribute("tabindex", previous)
  }
}
