import { useTranslation } from "react-i18next"
import { styles } from "./styles"
import { GoToIcon } from "./icons"

export function GoToTrigger({
  onOpen,
  compact = false,
  collapsed = false,
  shortcutEnabled = true
}: {
  onOpen: () => void
  compact?: boolean
  collapsed?: boolean
  shortcutEnabled?: boolean
}) {
  const { t } = useTranslation("nav")
  if (compact) {
    return (
      <button
        aria-haspopup="dialog"
        aria-label={t("nav:go_to.trigger")}
        className={styles.triggerTouch}
        data-testid="goto-trigger-touch"
        onClick={onOpen}
        type="button"
      >
        <GoToIcon name="search" />
      </button>
    )
  }
  return (
    <button
      aria-haspopup="dialog"
      aria-keyshortcuts={shortcutEnabled ? "g" : undefined}
      aria-label={t("nav:go_to.trigger")}
      title={collapsed ? t("nav:go_to.trigger") : undefined}
      className={`${styles.trigger} ${collapsed ? "w-9 justify-center" : "w-full justify-between px-3"}`}
      data-testid="goto-trigger"
      onClick={onOpen}
      type="button"
    >
      {collapsed ? <GoToIcon name="navigate" /> : <span>{t("nav:go_to.trigger")}</span>}
      {!collapsed && shortcutEnabled ? <kbd className={styles.triggerKey}>G</kbd> : null}
    </button>
  )
}
