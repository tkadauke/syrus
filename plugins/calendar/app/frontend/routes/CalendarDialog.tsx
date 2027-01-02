import { useState } from "react"
import { useLocation, useNavigate } from "react-router-dom"
import { Modal } from "@app/components/Modal"
import { Button, Form, Notice } from "@app/components/ui"
import { topFilterChildren, type FilterTree } from "@app/components/FilterBar"
import { encodeFilterTree } from "@app/components/filterBar/helpers"
import { useT } from "@app/hooks/useT"
import { dayKey, type CalendarOperation } from "./calendarActions"
import { addCalendarDays } from "./calendarLayout"

export function CalendarDialog({
  operation,
  close,
  selected,
  start,
  end,
  sources,
  filter,
  apply
}: {
  operation: Exclude<CalendarOperation, "today">
  close: () => void
  selected: Date
  start: Date
  end: Date
  sources: string[]
  filter: FilterTree
  apply: (date: Date, days?: number) => void
}) {
  const { t } = useT("calendar")
  const location = useLocation()
  const navigate = useNavigate()
  const [invalid, setInvalid] = useState(false)
  const range = operation === "range"
  const children = topFilterChildren(filter)
  const active = children.find((node) => "field" in node && node.field === "source" && node.op === "is")
  const current = active && "value" in active ? String(active.value) : ""
  const label = t("actions." + operation)
  return (
    <Modal open onClose={close} label={label}>
      <h2 className="mb-4 font-semibold">{label}</h2>
      <form
        className="space-y-4"
        onSubmit={(event) => {
          event.preventDefault()
          const values = new FormData(event.currentTarget)
          if (operation === "source") {
            const source = String(values.get("source") ?? "")
            const and = children.filter((node) => !("field" in node && node.field === "source"))
            if (source) and.push({ field: "source", op: "is", value: source })
            const params = new URLSearchParams(location.search)
            params.delete("action")
            if (and.length) params.set("q", encodeFilterTree({ and }))
            else params.delete("q")
            navigate({ pathname: location.pathname, search: params.toString() })
          } else {
            const first = new Date(values.get("start") + "T00:00:00")
            const last = range ? new Date(values.get("end") + "T00:00:00") : first
            const exclusive = addCalendarDays(last, 1)
            const days = Math.round((+exclusive - +first) / 86400000)
            if (!Number.isFinite(days) || days < 1 || days > 42 || +exclusive - +first > 42 * 86400000) {
              setInvalid(true)
              return
            }
            apply(first, range ? days : undefined)
          }
          close()
        }}
      >
        {operation === "source" ? (
          <Form.Field controlId="calendar-source">
            <Form.Label>{t("source_filter")}</Form.Label>
            <Form.Select name="source" defaultValue={current}>
              <option value="">{t("all_sources")}</option>
              {Array.from(new Set([...sources, current]))
                .filter(Boolean)
                .map((source) => (
                  <option key={source} value={source}>
                    {source}
                  </option>
                ))}
            </Form.Select>
          </Form.Field>
        ) : (
          <>
            <Form.Field controlId="calendar-start">
              <Form.Label>{range ? t("actions.start") : t("actions.date")}</Form.Label>
              <Form.Input type="date" required name="start" defaultValue={dayKey(range ? start : selected)} />
            </Form.Field>
            {range ? (
              <Form.Field controlId="calendar-end">
                <Form.Label>{t("actions.end")}</Form.Label>
                <Form.Input type="date" required name="end" defaultValue={dayKey(addCalendarDays(end, -1))} />
              </Form.Field>
            ) : null}
            {invalid ? <Notice tone="danger">{t("actions.invalid")}</Notice> : null}
          </>
        )}
        <div className="flex justify-end gap-2">
          <Button type="button" variant="secondary" onClick={close}>
            {t("actions.cancel")}
          </Button>
          <Button type="submit">{t("actions.apply")}</Button>
        </div>
      </form>
    </Modal>
  )
}
