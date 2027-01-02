// Settings data loads after navigation, so focus the matched control on mount.
export function actionFocus(action: string, id?: string | number) {
  const params = new URLSearchParams(window.location.search)
  if (params.get("action") !== action || (id !== undefined && String(id) !== params.get("target"))) return {}
  return { ref: focusOnce }
}

function focusOnce(element: HTMLElement | null) {
  if (!element) return
  if (element.tabIndex < 0) element.tabIndex = -1
  element.focus({ preventScroll: true })
  element.scrollIntoView?.({ block: "center" })
}
