import { useTranslation } from "react-i18next"
import { styles } from "./styles"
import { GoToIcon } from "./icons"
import { useGoToShortcutEnabled } from "./shortcut"

/** Visible quick-navigation entry point: a labelled `G` button on desktop, an icon button for touch. */
export function GoToTrigger({ onOpen, compact = false }: { onOpen: () => void; compact?: boolean }) {
  const { t } = useTranslation("nav")
  const shortcutEnabled = useGoToShortcutEnabled()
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
      className={styles.trigger}
      data-testid="goto-trigger"
      onClick={onOpen}
      type="button"
    >
      <span>{t("nav:go_to.trigger")}</span>
      {shortcutEnabled ? <kbd className={styles.triggerKey}>G</kbd> : null}
    </button>
  )
}
