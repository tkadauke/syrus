import { useTranslation } from "react-i18next"
import * as styles from "./goToStyles"
import { useGoTo } from "./GoToProvider"

// Header trigger. Separate from the sidebar Search field, which is untouched.
export function GoToTrigger({ className = "", showKey = true }: { className?: string; showKey?: boolean }) {
  const { t } = useTranslation("nav")
  const { open, enabled } = useGoTo()
  if (!enabled) return null
  return (
    <button
      aria-keyshortcuts="G"
      aria-label={t("nav:go_to.trigger")}
      className={`${styles.trigger} ${className}`}
      data-testid="go-to-trigger"
      onClick={open}
      title={t("nav:go_to.trigger_title")}
      type="button"
    >
      <svg
        aria-hidden="true"
        className="h-[18px] w-[18px] shrink-0"
        fill="none"
        stroke="currentColor"
        strokeLinecap="round"
        strokeLinejoin="round"
        strokeWidth="1.7"
        viewBox="0 0 24 24"
      >
        <circle cx="12" cy="12" r="9" />
        <path d="m15.5 8.5-2 5-5 2 2-5z" />
      </svg>
      {showKey ? <kbd className={styles.triggerKey}>G</kbd> : null}
    </button>
  )
}
