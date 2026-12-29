import { useId } from "react"
import { Input } from "../../components/Input"
import { useT } from "../../hooks/useT"

type DependencyPickerProps<T extends string | number> = {
  label: string
  noMatches: string
  query: string
  options: Array<{ label: string; value: T }>
  disabled: boolean
  onQuery: (query: string) => void
  onChoose: (value: T) => void
  onCancel: () => void
}

export function DependencyPicker<T extends string | number>({
  label,
  noMatches,
  query,
  options,
  disabled,
  onQuery,
  onChoose,
  onCancel
}: DependencyPickerProps<T>) {
  const { t } = useT("jobs")
  const inputId = useId()

  return (
    <div
      className="mt-3 border-t border-border pt-3"
      onKeyDown={(event) => {
        if (event.key !== "Escape" || disabled) return
        event.preventDefault()
        event.stopPropagation()
        onCancel()
      }}
    >
      <div className="mb-1 flex flex-wrap items-center justify-between gap-2">
        <label className="text-xs font-medium uppercase text-text-secondary" htmlFor={inputId}>
          {label}
        </label>
        <button
          className="py-1 text-xs text-text-secondary hover:underline disabled:cursor-not-allowed disabled:opacity-50"
          disabled={disabled}
          onClick={onCancel}
          type="button"
        >
          {t("cancel")}
        </button>
      </div>
      <Input
        aria-autocomplete="list"
        autoFocus
        disabled={disabled}
        id={inputId}
        onChange={(event) => onQuery(event.target.value)}
        placeholder={t("dependency_search_placeholder")}
        type="search"
        value={query}
      />
      {options.length > 0 ? (
        <div className="mt-1 max-h-56 overflow-y-auto rounded border border-border bg-surface py-1">
          {options.map((option) => (
            <button
              className="block w-full break-words px-3 py-1.5 text-left text-sm text-text-primary hover:bg-surface-raised disabled:opacity-50"
              disabled={disabled}
              key={option.value}
              onClick={() => onChoose(option.value)}
              type="button"
            >
              {option.label}
            </button>
          ))}
        </div>
      ) : query.trim() ? (
        <p className="mt-1 px-3 py-1.5 text-sm text-text-secondary">{noMatches}</p>
      ) : null}
    </div>
  )
}
