import { Select } from "../../components/Select"
import { useState } from "react"
import { Modal } from "../../components/Modal"
import { Button } from "../../components/Button"
import { useT } from "../../hooks/useT"
import { errorMessage } from "../../lib/errorMessage"
import { actionLabel } from "../../actions/chatTargets"

export type ActionFormSpec = {
  key: string
  initial?: string
  detail?: string
  positions?: number
  submit(value: string): Promise<void>
}

export function ActionForm({ spec, close }: { spec: ActionFormSpec; close(): void }) {
  const { t } = useT("chat")
  const [value, setValue] = useState(spec.initial ?? "")
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState("")
  const title = actionLabel(spec.key)
  return (
    <Modal
      open
      label={title}
      onClose={() => {
        if (!busy) close()
      }}
    >
      <form
        className="space-y-4"
        onSubmit={async (event) => {
          event.preventDefault()
          if (busy) return
          setBusy(true)
          try {
            await spec.submit(value)
            close()
          } catch (cause) {
            // handled-error-expected: the API layer reports request failures, keep the draft open for correction.
            setError(errorMessage(cause, t("command_failed")))
            setBusy(false)
          }
        }}
      >
        <h2 className="font-semibold">{title}</h2>
        {spec.detail && <p className="max-h-48 overflow-auto whitespace-pre-wrap break-words text-sm">{spec.detail}</p>}
        {spec.positions ? (
          <Select aria-label={actionLabel("position")} value={value} onChange={(e) => setValue(e.target.value)}>
            {Array.from({ length: spec.positions }, (_, i) => (
              <option key={i} value={i}>
                {i + 1}
              </option>
            ))}
          </Select>
        ) : (
          spec.initial !== undefined && (
            <textarea
              aria-label={title}
              className="w-full rounded border border-border bg-surface p-2"
              rows={4}
              required
              maxLength={spec.key === "bookmark" ? 120 : undefined}
              value={value}
              onChange={(e) => setValue(e.target.value)}
            />
          )
        )}
        {error && (
          <p role="alert" className="text-danger-text">
            {error}
          </p>
        )}
        <div className="flex justify-end gap-2">
          <Button variant="secondary" disabled={busy} onClick={close} type="button">
            {t("cancel")}
          </Button>
          <Button disabled={busy || (spec.initial !== undefined && !value.trim())} type="submit">
            {title}
          </Button>
        </div>
      </form>
    </Modal>
  )
}
