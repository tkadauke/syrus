import { useT } from "../../hooks/useT"
import type { Row, Target } from "../../actions/types"
import { Button } from "../Button"
import { Input } from "../Input"
import { Select } from "../Select"

export function identity(target: Target) {
  const prefix = target.type.toUpperCase() + "-"
  return target.id.toUpperCase().startsWith(prefix) ? target.id : prefix + target.id
}

export type Values = Record<string, string>
export function ActionDetails({
  row,
  choice,
  targets,
  values,
  change,
  review,
  cancel,
  submit,
  busy
}: {
  choice?: string
  row: Row
  targets: readonly Target[]
  values: Values
  change: (values: Values) => void
  review: boolean
  cancel: () => void
  submit: (input: unknown) => void
  busy: boolean
}) {
  const { t } = useT("nav")
  const fields = row.fields ?? [{ key: "value", label: t("palette.details") }]
  const needsDetails = row.flow !== "confirmation"
  function input() {
    if (!row.fields) return values.value?.trim()
    return Object.fromEntries(
      fields.map((field) => {
        const text = values[field.key]?.trim() ?? ""
        return [field.key, field.type === "number" && text ? Number(text) : text]
      })
    )
  }
  return (
    <form
      className="min-h-0 flex-1 space-y-4 overflow-auto p-5 text-sm"
      onSubmit={(event) => {
        event.preventDefault()
        submit(input())
      }}
    >
      <h2 className="text-[19px] font-semibold">
        {row.group}: {row.label}
      </h2>
      {choice && <p>{choice}</p>}
      {targets.length > 0 && <p className="break-words font-mono">{targets.map(identity).join(", ")}</p>}
      {row.description && <p>{row.description}</p>}
      {needsDetails &&
        fields.map((field) => {
          const value = values[field.key] ?? ""
          const props = {
            value,
            required: !field.optional,
            disabled: busy,
            onChange: (event: React.ChangeEvent<HTMLInputElement | HTMLSelectElement>) => change({ ...values, [field.key]: event.target.value })
          }
          return review ? (
            <p key={field.key} className="whitespace-pre-wrap break-words">
              <b>{field.label}</b> {field.options?.find((option) => option.value === value)?.label ?? value}
            </p>
          ) : (
            <label key={field.key} className="block space-y-1">
              <span>{field.label}</span>
              {field.options ? (
                <Select {...props}>
                  <option value="">{t("palette.choose")}</option>
                  {field.options.map((option) => (
                    <option key={option.value} value={option.value}>
                      {option.label}
                    </option>
                  ))}
                </Select>
              ) : (
                <Input {...props} type={field.type ?? "text"} autoComplete="off" pattern={field.optional || field.type === "number" ? undefined : ".*\\S.*"} />
              )}
            </label>
          )
        })}
      {review && <p>{row.consequence ?? t("palette.check", { label: row.label })}</p>}
      <div className="flex flex-wrap justify-end gap-2">
        <Button type="button" variant="secondary" onClick={cancel} disabled={busy}>
          {t("palette.cancel")}
        </Button>
        <Button type="submit" disabled={busy}>
          {t(review ? "palette.confirm" : row.flow === "form-confirmation" ? "palette.review" : "palette.apply")}
        </Button>
      </div>
    </form>
  )
}
