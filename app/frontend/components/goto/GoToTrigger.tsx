import { useTranslation } from "react-i18next"
import { styles } from "./styles"
import { GoToIcon } from "./icons"

// The rendered trigger the Go to dialog returns focus to; the layout swaps
// the sidebar and touch triggers as the viewport changes.
export function currentGoToTrigger(): HTMLElement | null {
  return Array.from(document.querySelectorAll<HTMLElement>("[data-goto-trigger]")).find((trigger) => trigger.getClientRects().length > 0) ?? document.querySelector<HTMLElement>("[data-goto-trigger]")
}

export function GoToTrigger({
  onOpen,
  touch = false,
  collapsed = false,
  shortcutEnabled = true
}: {
  onOpen: () => void
  touch?: boolean
  collapsed?: boolean
  shortcutEnabled?: boolean
}) {
  const { t } = useTranslation("nav")
  const label = t("nav:go_to.trigger")
  return (
    <button
      aria-haspopup="dialog"
      aria-keyshortcuts={!touch && shortcutEnabled ? "g" : undefined}
      aria-label={label}
      title={touch ? undefined : !collapsed && shortcutEnabled ? `${label} (G)` : label}
      className={collapsed ? styles.triggerRail : `${styles.triggerIcon} ${touch ? "h-11 w-11" : "h-9 w-9"}`}
      data-testid={touch ? "goto-trigger-touch" : "goto-trigger"}
      data-goto-trigger=""
      onClick={onOpen}
      type="button"
    >
      <GoToIcon name={collapsed ? "navigate" : "search"} />
    </button>
  )
}
