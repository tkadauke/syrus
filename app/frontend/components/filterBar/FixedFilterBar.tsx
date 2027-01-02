import type { RefObject } from "react"
import { Button } from "../Button"
import { Input } from "../Input"
import { Select } from "../Select"
import { filterOptions, isFilterChip, topFilterChildren } from "./helpers"
import type { FilterSchemaField, FilterTree } from "./types"

// A fixed set of always-visible fields for transient, in-memory lists.
// Editing the filter must not navigate away from the underlying page.
export function FixedFilterBar({
  filter,
  filterSchema,
  onChange,
  resetLabel,
  inputRef,
  className
}: {
  filter: FilterTree
  filterSchema: (FilterSchemaField & { placeholder: string })[]
  onChange: (filter: FilterTree) => void
  resetLabel: string
  inputRef: RefObject<HTMLInputElement>
  className: string
}) {
  const chips = topFilterChildren(filter).filter(isFilterChip)
  return (
    <form className={className} onSubmit={(event) => event.preventDefault()} onReset={() => onChange({})}>
      {filterSchema.map((meta) => {
        const value = String(chips.find((chip) => chip.field === meta.field)?.value ?? "")
        function update(next: string) {
          const and = chips.filter((chip) => chip.field !== meta.field)
          if (next) and.push({ field: meta.field, op: meta.operators[0], value: next })
          onChange({ and })
        }
        return meta.free_text_search ? (
          <Input
            key={meta.field}
            ref={inputRef}
            type="search"
            className="col-span-full min-w-0 lg:col-span-1"
            aria-label={meta.label}
            placeholder={meta.placeholder}
            value={value}
            onChange={(event) => update(event.target.value)}
          />
        ) : (
          <Select key={meta.field} className="min-w-0" aria-label={meta.label} value={value} onChange={(event) => update(event.target.value)}>
            <option value="">{meta.placeholder}</option>
            {filterOptions(meta).map((option) => (
              <option key={option.value} value={option.value}>
                {option.label}
              </option>
            ))}
          </Select>
        )
      })}
      <Button type="reset" variant="secondary" className="col-span-full lg:col-span-1">
        {resetLabel}
      </Button>
    </form>
  )
}
