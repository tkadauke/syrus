import { useState } from "react"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { useT } from "@app/hooks/useT"
import { RefusalList } from "./RefusalList"
import type { DisableBody } from "../api/monitors"

// A reason (required) and an optional expiry for disabling a monitor or one
// step. Without an expiry the disable has no end: for a step that loosens the
// check, so it is held for approval.
export function DisableForm({
  error,
  label,
  noExpiryHint,
  onCancel,
  onSubmit,
  pending
}: {
  error: unknown
  label: string
  noExpiryHint: string
  onCancel: () => void
  onSubmit: (body: DisableBody) => void
  pending: boolean
}) {
  const { t } = useT("monitors")
  const [reason, setReason] = useState("")
  const [until, setUntil] = useState("")

  return (
    <form
      aria-label={label}
      className="space-y-2 rounded-[var(--radius-panel)] border border-border bg-surface-subtle p-3"
      onSubmit={(event) => {
        event.preventDefault()
        onSubmit({ reason, ...(until ? { until: new Date(until).toISOString() } : {}) })
      }}
    >
      <div className="flex flex-wrap items-end gap-3">
        <label className="min-w-48 flex-1 space-y-1 text-sm">
          <span className="text-text-muted">{t("disable_reason")}</span>
          <Input onChange={(event) => setReason(event.target.value)} required value={reason} />
        </label>
        <label className="space-y-1 text-sm">
          <span className="text-text-muted">{t("disable_expiry")}</span>
          <Input fullWidth={false} onChange={(event) => setUntil(event.target.value)} type="datetime-local" value={until} />
        </label>
        <Button disabled={pending || reason.trim() === ""} type="submit" variant="danger">
          {t("disable_confirm")}
        </Button>
        <Button onClick={onCancel} type="button" variant="secondary">
          {t("cancel")}
        </Button>
      </div>
      {until === "" ? <p className="text-xs text-text-muted">{noExpiryHint}</p> : null}
      {error ? <RefusalList error={error} fallback={t("disable_error")} /> : null}
    </form>
  )
}
