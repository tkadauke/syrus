import { useEffect, useRef, useState } from "react"

// Relative commands let one path draw all observations with the same glyph as the key.
export const symbols = [
  "m-3 0a3 3 0 1 0 6 0a3 3 0 1 0 -6 0z",
  "m-3 -3h6v6h-6z",
  "m0 -4l4 7h-8z",
  "m0 -4l4 4 -4 4 -4 -4z",
  "m-1 -4h2v3h3v2h-3v3h-2v-3h-3v-2h3z",
  "m-4 -3h8l-4 6z"
]

const hatches = ["", "M-1 1L1 -1M0 6L6 0M5 7L7 5", "M0 3H6", "M-1 5L1 7M0 0L6 6M5 -1L7 1", "M3 0V6", "M0 3H6M3 0V6"]

export function BarKey({ id, color, index }: { id: string; color: string; index: number }) {
  return (
    <svg aria-hidden width="16" height="12" className="shrink-0">
      <defs>
        <pattern id={id} patternUnits="userSpaceOnUse" width="6" height="6">
          <rect width="6" height="6" fill={color} />
          <path d={hatches[index]} stroke="var(--color-surface)" strokeWidth="1.5" />
        </pattern>
      </defs>
      <rect width="16" height="12" fill={`url(#${id})`} />
    </svg>
  )
}

// Keep glyphs and pattern tiles in CSS pixels even in narrow and expanded charts.
export function usePlotSize(measure: boolean) {
  const ref = useRef<SVGSVGElement>(null)
  const [size, setSize] = useState({ width: 1000, height: 200 })
  useEffect(() => {
    if (!measure || !ref.current || typeof ResizeObserver === "undefined") return
    const observer = new ResizeObserver(([entry]) => {
      const { width, height } = entry.contentRect
      if (width && height) setSize({ width, height })
    })
    observer.observe(ref.current)
    return () => observer.disconnect()
  }, [measure])
  return { ref, width: measure ? size.width : 1000, height: measure ? size.height : 200 }
}
