import { useTranslation } from "react-i18next"
import { styles } from "./styles"
import { GoToIcon } from "./icons"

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
      onClick={onOpen}
      type="button"
    >
      <GoToIcon name={collapsed ? "navigate" : "search"} />
    </button>
  )
}

export function ActionsTrigger({ onOpen, touch, collapsed, shortcut }: { onOpen: () => void; touch?: boolean; collapsed?: boolean; shortcut: string | null }) {
  const { t } = useTranslation("nav")
  const label = t("palette.open")
  return (
    <button
      type="button"
      aria-label={label}
      aria-haspopup="dialog"
      aria-keyshortcuts={shortcut ?? undefined}
      title={shortcut ? `${label} (${shortcut})` : label}
      className={collapsed ? styles.triggerRail : `${styles.triggerIcon} ${touch ? "h-11 w-11" : "h-9 w-9"}`}
      onClick={onOpen}
    >
      <GoToIcon name="actions" />
    </button>
  )
}
