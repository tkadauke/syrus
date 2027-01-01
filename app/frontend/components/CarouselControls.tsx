import { ChevronIcon } from "./ChevronIcon"

export type CarouselLabels = {
  position: (index: number, count: number) => string
  previous: string
  next: string
}

export function CarouselControls({
  activeIndex,
  count,
  labels,
  onSelect
}: {
  activeIndex: number
  count: number
  labels: CarouselLabels
  onSelect: (index: number) => void
}) {
  if (count < 2 || activeIndex < 0) return null

  return (
    <div className="flex flex-wrap items-center justify-between gap-2 text-xs text-text-secondary">
      <span className="font-medium" role="status">
        {labels.position(activeIndex + 1, count)}
      </span>
      <div className="flex items-center gap-1">
        <button
          aria-label={labels.previous}
          className="inline-flex h-7 w-7 items-center justify-center rounded border border-border bg-surface hover:bg-surface-muted"
          onClick={() => onSelect((activeIndex - 1 + count) % count)}
          type="button"
        >
          <ChevronIcon className="h-4 w-4 rotate-180" />
        </button>
        <button
          aria-label={labels.next}
          className="inline-flex h-7 w-7 items-center justify-center rounded border border-border bg-surface hover:bg-surface-muted"
          onClick={() => onSelect((activeIndex + 1) % count)}
          type="button"
        >
          <ChevronIcon className="h-4 w-4" />
        </button>
      </div>
    </div>
  )
}
