import { useEffect, useRef, useState, type FormEvent } from "react"
import { Input } from "../../components/Input"
import { parseScheduleTime } from "../../lib/scheduleTime"
import { primaryButton, secondaryButton } from "./utils"
import { useT } from "../../hooks/useT"

export function ScheduleMessageModal({
  initialTime = "",
  initialBody = "",
  submitting = false,
  blockedReason,
  onCancel,
  onSchedule
}: {
  initialTime?: string
  initialBody?: string
  submitting?: boolean
  blockedReason?: string
  onCancel: () => void
  onSchedule: (input: { fireAt: Date; body: string }) => void
}) {
  const { t } = useT("chat")
  const [timeText, setTimeText] = useState(initialTime)
  const [body, setBody] = useState(initialBody)
  const [error, setError] = useState<string | null>(null)
  const timeRef = useRef<HTMLInputElement | null>(null)

  useEffect(() => {
    timeRef.current?.focus()
  }, [])

  useEffect(() => {
    if (submitting) return

    function handleKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") onCancel()
    }

    document.addEventListener("keydown", handleKeyDown)
    return () => document.removeEventListener("keydown", handleKeyDown)
  }, [onCancel, submitting])

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (blockedReason || submitting) return
    const fireAt = parseScheduleTime(timeText)
    const trimmedBody = body.trim()

    if (!fireAt) {
      setError(t("schedule_message_invalid_time"))
      return
    }

    if (!trimmedBody) {
      setError(t("schedule_message_blank"))
      return
    }

    setError(null)
    onSchedule({ fireAt, body: trimmedBody })
  }

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4" onClick={submitting ? undefined : onCancel} role="presentation">
      <section
        aria-labelledby="schedule-message-title"
        aria-modal="true"
        className="w-full max-w-md rounded border border-gray-200 bg-white p-4 shadow-xl dark:border-gray-700 dark:bg-gray-900"
        onClick={(event) => event.stopPropagation()}
        role="dialog"
      >
        <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100" id="schedule-message-title">
          {t("schedule_message_title")}
        </h2>
        <form className="mt-4 space-y-4" onSubmit={submit}>
          <label className="block">
            <span className="text-sm font-medium text-gray-700 dark:text-gray-300">{t("schedule_message_time")}</span>
            <Input
              className="mt-1"
              disabled={submitting}
              onChange={(event) => setTimeText(event.target.value)}
              placeholder={t("schedule_message_time_placeholder")}
              ref={timeRef}
              type="text"
              value={timeText}
            />
          </label>
          <label className="block">
            <span className="text-sm font-medium text-gray-700 dark:text-gray-300">{t("schedule_message_message")}</span>
            <textarea
              className="mt-1 block min-h-28 w-full resize-y rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 focus:border-brand focus:ring-brand dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
              disabled={submitting}
              onChange={(event) => setBody(event.target.value)}
              value={body}
            />
          </label>
          {blockedReason || error ? (
            <p role="alert" className="text-sm text-danger-text">
              {blockedReason || error}
            </p>
          ) : null}
          <div className="flex justify-end gap-2">
            <button className={secondaryButton()} disabled={submitting} onClick={onCancel} type="button">
              {t("cancel")}
            </button>
            <button className={primaryButton()} disabled={submitting || !!blockedReason} type="submit">
              {t("schedule_message_submit")}
            </button>
          </div>
        </form>
      </section>
    </div>
  )
}
