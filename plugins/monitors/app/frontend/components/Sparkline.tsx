type SparklineProps = {
  values: number[]
  label: string
  width?: number
  height?: number
}

// A small duration trend: one point per run, oldest on the left. It carries
// no axes; the label tells assistive technology what it plots.
export function Sparkline({ values, label, width = 96, height = 24 }: SparklineProps) {
  if (values.length === 0) return <span className="text-text-muted">—</span>

  const max = Math.max(...values)
  const min = Math.min(...values)
  const range = max - min || 1
  const step = values.length > 1 ? width / (values.length - 1) : 0
  const points = values.map((value, index) => `${(index * step).toFixed(1)},${(height - 2 - ((value - min) / range) * (height - 4)).toFixed(1)}`)

  return (
    <svg aria-label={label} className="text-text-muted" data-testid="sparkline" height={height} role="img" viewBox={`0 0 ${width} ${height}`} width={width}>
      {values.length === 1 ? (
        <circle cx={width / 2} cy={height / 2} fill="currentColor" r={2} />
      ) : (
        <polyline fill="none" points={points.join(" ")} stroke="currentColor" strokeLinejoin="round" strokeWidth={1.5} />
      )}
    </svg>
  )
}
