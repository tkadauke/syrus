import { useState } from "react"
import { Button } from "@app/components/Button"
import { Form } from "@app/components/ui/Form"
import { useT } from "@app/hooks/useT"
import type { DisableInput } from "../api/monitors"

// A reason and an optional expiry, the two things disabling a monitor or a
// step needs. An empty expiry means until someone enables it again; for a step
// that loosens the check, so the change waits for approval.
export function DisableForm({
  idPrefix,
  pending,
  onSubmit,
  onCancel
}: {
  idPrefix: string
  pending: boolean
  onSubmit: (input: DisableInput) => void
  onCancel: () => void
}) {
  const { t } = useT("monitors")
  const [reason, setReason] = useState("")
  const [until, setUntil] = useState("")

  return (
    <form
      className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-3"
      onSubmit={(event) => {
        event.preventDefault()
        onSubmit({ reason, until: until ? new Date(until).toISOString() : null })
      }}
    >
      <div className="flex flex-wrap items-end gap-3">
        <Form.Field className="min-w-48 flex-1" controlId={`${idPrefix}-reason`}>
          <Form.Label>{t("disable_reason_label")}</Form.Label>
          <Form.Input onChange={(event) => setReason(event.target.value)} value={reason} />
        </Form.Field>
        <Form.Field controlId={`${idPrefix}-until`}>
          <Form.Label>{t("disable_until_label")}</Form.Label>
          <Form.Input fullWidth={false} onChange={(event) => setUntil(event.target.value)} type="datetime-local" value={until} />
        </Form.Field>
        <Button disabled={pending} type="submit">
          {pending ? t("editor_saving") : t("disable_confirm")}
        </Button>
        <Button onClick={onCancel} variant="secondary">
          {t("cancel")}
        </Button>
      </div>
      <p className="text-xs text-text-muted">{t("disable_until_help")}</p>
    </form>
  )
}
