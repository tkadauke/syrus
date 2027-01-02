export type Point = [number, number | null]
export type Series = { name: string; unit: string; points: Point[] }
export type Column = { header: string; name: string; selected: boolean; unit?: string }
export type Table = { columns: Column[]; rows: string[][]; time: number; exported?: boolean }
export type Problem = { error: string; row?: number; column?: string }
export const byteLimit = 500_000
const numeric = /^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/
const iso = /^(\d{4}-\d\d-\d\d)T(?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d{1,3})?)?(?:Z|[+-](?:[01]\d|2[0-3]):?[0-5]\d)$/i

export function parseStamp(raw: string) {
  const date = iso.exec(raw)?.[1],
    stamp = Date.parse(raw)
  if (
    !date ||
    !Number.isFinite(stamp) ||
    stamp < -30610224000000 ||
    stamp > 253402300799999 ||
    new Date(date + "T00:00:00Z").toISOString().slice(0, 10) !== date
  )
    return undefined
  return stamp
}

// Detect the separator outside quotes and stop before allocating an oversized table.
export function readTable(input: string): Table | Problem {
  if (new TextEncoder().encode(input).length > byteLimit) return { error: "size" }
  const text = input.replace(/^\uFEFF/, "").replace(/\r\n?/g, "\n")
  const records: string[][] = []
  let record: string[] = [],
    field = "",
    quoted = false,
    closed = false,
    delimiter = ""
  for (let i = 0; i <= text.length; i++) {
    const c = text[i] ?? "\n"
    if (quoted) {
      if (c !== '"') field += c
      else if (text[i + 1] === '"') {
        field += '"'
        i++
      } else {
        quoted = false
        closed = true
      }
      continue
    }
    if (!delimiter && (c === "," || c === "\t")) delimiter = c
    if (c === "\n" || c === delimiter) {
      record.push(field.trim())
      if (record.length > 20) return { error: "limits" }
      field = ""
      closed = false
      if (c === "\n") {
        if (record.length > 1 || record[0]) records.push(record)
        if (records.length > 2001) return { error: "limits" }
        record = []
      }
    } else if (c === '"' && !field && !closed) quoted = true
    else if (c === '"' || closed) return { error: "quotes", row: records.length + 1 }
    else field += c
  }
  if (quoted) return { error: "quotes", row: records.length + 1 }
  const [headers, ...rows] = records
  if (!rows.length || headers.length < 2) return { error: "limits" }
  const exported = headers[0].startsWith(exportPrefix)
  const shared = exported ? headers[0].slice(exportPrefix.length) : undefined
  if (exported) {
    if (!shared || shared.length > 32) return { error: "units" }
    for (let i = 1; i < headers.length; i++) headers[i] = headers[i].replace(/^'/, "")
  }
  const names = exported ? headers.slice(1) : headers
  if (names.some((h) => !h || h.length > 100) || new Set(names).size !== names.length) return { error: "headers" }
  const bad = rows.findIndex((row) => row.length !== headers.length)
  if (bad >= 0) return { error: "width", row: bad + 2 }
  const time = Math.max(
    0,
    headers.findIndex((h) => /time|date/i.test(h))
  )
  const columns = headers.map((header, i) => ({
    header,
    name: header,
    selected: rows.some((row) => numeric.test(row[i])),
    unit: shared ?? header.match(/\[([^\]]+)\]$/)?.[1]?.trim() ?? header.match(/(?:_|\s|\()(ms|s|µs|ns|MB|KB|GB|%|bytes)\)?$/)?.[1]
  }))
  return { columns, rows, time, exported }
}

export function preview({ columns, time, rows, exported }: Table, unit: string): Series[] | Problem {
  const selected = columns.filter((c, i) => c.selected && i !== time)
  if (
    !selected.length ||
    selected.length > 6 ||
    selected.some((c) => !c.name.trim()) ||
    new Set(selected.map((c) => c.name.trim().toLowerCase())).size !== selected.length
  )
    return { error: "selection" }
  if (!unit || selected.some((c) => c.unit && c.unit !== unit)) return { error: "units" }
  const series: Series[] = selected.map((c) => ({ name: c.name.trim(), unit, points: [] }))
  const indexes = selected.map((c) => columns.indexOf(c))
  const samples = selected.map(() => new Map<number, number | null>())
  for (const [index, fields] of rows.entries()) {
    const row = index + 2
    const stamp = parseStamp(fields[time])
    if (stamp === undefined) return { error: "timestamp", row }
    for (const [i, column] of indexes.entries()) {
      const value = fields[column]
      if (exported && value === "N/A") continue
      const observation = value ? Number(value) : null
      if (observation !== null) {
        const columnName = columns[column].header
        if (!numeric.test(value) || !Number.isFinite(observation)) return { error: "number", row, column: columnName }
        const underflow = observation === 0 && /[1-9]/.test(value.split(/[eE]/, 1)[0])
        if (underflow || Math.abs(observation) > Number.MAX_SAFE_INTEGER) return { error: "precision", row, column: columnName }
      }
      const points = samples[i]
      if (value && points.get(stamp) != null) return { error: "duplicate", row }
      if (value || !points.has(stamp)) points.set(stamp, observation)
    }
  }
  for (const [i, line] of series.entries()) {
    line.points = [...samples[i]]
    if (!line.points.some(([, v]) => v !== null)) return { error: "emptySeries", column: line.name }
    line.points.sort((a, b) => a[0] - b[0])
  }
  return series
}

// The time header identifies our wide export. An empty cell is an explicit
// gap, while N/A means this series did not sample at another series' time.
const exportPrefix = "timestamp (UTC) · "
const dangerous = /^['=+@\-\s＝＋－＠]/
export function graphCSV(series: Series[]) {
  const quote = (value: string) => '"' + value.replaceAll('"', '""') + '"'
  const header = [exportPrefix + series[0].unit, ...series.map(({ name }) => (dangerous.test(name) ? "'" + name : name))]
  const columns = series.map((line) => new Map(line.points))
  const times = [...new Set(series.flatMap((line) => line.points.map(([stamp]) => stamp)))].sort((a, b) => a - b)
  return [
    header.map(quote).join(","),
    ...times.map((time) => [new Date(time).toISOString(), ...columns.map((col) => (col.has(time) ? (col.get(time) ?? "") : "N/A"))].join(","))
  ].join("\r\n")
}
