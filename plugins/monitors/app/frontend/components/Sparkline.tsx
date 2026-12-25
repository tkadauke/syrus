// A tiny line of run durations, oldest first. Decorative detail for the list:
// the label carries the latest value for assistive technology.
export function Sparkline({ values, label }: { values: number[]; label: string }) {
  if (values.length === 0) return <span aria-hidden="true">–</span>

  const width = 96
  const height = 24
  const max = Math.max(...values)
  const min = Math.min(...values)
  const span = max - min || 1
  const step = values.length > 1 ? width / (values.length - 1) : 0
  const points = values.map((value, index) => `${(index * step).toFixed(1)},${(height - 2 - ((value - min) / span) * (height - 4)).toFixed(1)}`).join(" ")

  return (
    <svg aria-label={label} className="text-brand" data-testid="duration-sparkline" height={height} role="img" viewBox={`0 0 ${width} ${height}`} width={width}>
      {values.length === 1 ? (
        <circle cx={width / 2} cy={height / 2} fill="currentColor" r={2} />
      ) : (
        <polyline fill="none" points={points} stroke="currentColor" strokeLinejoin="round" strokeWidth={1.5} />
      )}
    </svg>
  )
}
