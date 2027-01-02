import { useEffect } from "react"
import { useLocation } from "react-router-dom"

// Mount with the loaded form. Only registered controls may be targeted by a URL.
export function useSettingDestination(fields: readonly { id: string }[]) {
  const { hash, key } = useLocation()
  useEffect(() => {
    const field = fields.find((item) => hash === `#${item.id}`)
    if (!field) return
    const control = document.getElementById(field.id)
    const row = control?.parentElement
    if (!control || !row || control.closest("[hidden], [inert]")) return
    for (let section = row.closest("details"); section; section = section.parentElement?.closest("details") ?? null) {
      section.open = true
    }

    // Focusing the row keeps typing and wheel events away from numeric inputs.
    const previous = row.getAttribute("tabindex")
    row.tabIndex = -1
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
  }, [fields, hash, key])
}
