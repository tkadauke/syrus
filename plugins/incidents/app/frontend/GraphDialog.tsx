import { useMemo, useRef, useState } from "react"
import { GraphModal, PublishError, usePublish, type Access } from "./GraphHistory"
import { MarkerEditor } from "./GraphMarkers"
import { validMarker, type Marker } from "./graphData"
import type { Graph } from "./Graphs"
import { Button } from "@app/components/Button"
import { Card } from "@app/components/Card"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import { GraphPlot, type Plot } from "./GraphPlot"
import { byteLimit, preview, readTable, type Column, type Table, type Problem } from "./graphImport"

const sample = [
  "timestamp,API p50,API p95",
  ...[26, 36, 31, 26, 37, 117, 545, 1080, 1800, 1600, 2050, 1780, 1340, 620, 152, 70, 36, 31, 32, 24, 31, 26].map((v, i) =>
    [new Date(Date.UTC(2026, 0, 1, 0, i)).toISOString(), Math.round(v / 5), v].join(",")
  )
].join("\n")

export function GraphDialog({ graph, ...access }: Access & { graph?: Graph }) {
  const { t } = useT("incidents")
  const { close } = access
  const [importing, setImporting] = useState(!graph)
  const [summary, setSummary] = useState("")
  const [existing, setExisting] = useState(() => graph?.series.map((line) => ({ ...line, selected: true })) ?? [])
  const file = useRef<HTMLInputElement>(null)
  const [reading, setReading] = useState(false)
  const [raw, setRaw] = useState("")
  const [demo, setDemo] = useState(false)
  const [data, setData] = useState<Table | Problem>()
  // Keep only user overrides, independent of transient CSV parse failures.
  const choices = useRef(new Map<string, Partial<Pick<Column, "name" | "selected">>>())
  const timeHeader = useRef<string | undefined>(undefined)
  const customUnit = useRef(false)
  const [title, setTitle] = useState(graph?.title ?? "")
  const [caption, setCaption] = useState(graph?.caption ?? "")
  const [source, setSource] = useState(graph?.source ?? "")
  const [unit, setUnit] = useState(graph?.unit ?? "ms")
  const [pinned, setPinned] = useState(graph?.pinned ?? false)
  const [impact, setImpact] = useState(graph?.impact ?? true)
  const [markers, setMarkers] = useState<Marker[]>(graph?.markers ?? [])
  const [plot, setPlot] = useState<Plot>(graph?.plot ?? "line")
  const table = data && "columns" in data ? data : undefined
  const result = useMemo(() => (table ? preview(table, unit.trim()) : undefined), [table, unit])
  const kept = existing.filter((line) => line.selected).map(({ name, points }) => ({ name: name.trim(), unit: unit.trim(), points }))
  const combined = [...kept, ...(Array.isArray(result) ? result : [])]
  const invalidSelection =
    !combined.length ||
    combined.length > 6 ||
    combined.some((line) => !line.name) ||
    new Set(combined.map((line) => line.name.toLowerCase())).size !== combined.length
  const tooMany = new Set(combined.flatMap((line) => line.points.map(([stamp]) => stamp))).size > 2000
  const error: Problem | undefined =
    data && "error" in data
      ? data
      : result && !Array.isArray(result)
        ? result
        : importing && !result
          ? undefined
          : invalidSelection
            ? { error: "selection" }
            : tooMany
              ? { error: "limits" }
              : undefined
  const series = !error && (!importing || Array.isArray(result)) ? combined : undefined
  const save = usePublish(access)
  function submit() {
    save.mutate({
      ...(graph ? { id: graph.id, expected_version: graph.version, change_summary: summary.trim() } : { expected_version: 0 }),
      title,
      caption,
      source: source.trim() || t("graph.local"),
      plot,
      pinned,
      impact,
      markers: markers.map(({ kind, label, at, end }) => ({ kind, label, at: new Date(at).toISOString(), end: end ? new Date(end).toISOString() : undefined })),
      unit: unit.trim(),
      series,
      sample: demo
    })
  }
  function load(value: string, example = false) {
    save.reset()
    if (!graph && (demo || example)) {
      setTitle(example ? t("graph.sampleTitle") : "")
      setCaption(example ? t("graph.sampleCaption") : "")
      setSource(example ? t("graph.sampleSource") : "")
      setUnit("ms")
    }
    setDemo(example)
    const parsed = value.trim() ? readTable(value) : undefined
    setRaw(parsed && "error" in parsed && parsed.error === "size" ? "" : value)
    if (!parsed || example || demo) {
      choices.current.clear()
      timeHeader.current = undefined
      customUnit.current = false
    }
    if (parsed && "columns" in parsed) {
      const time = parsed.columns.findIndex((c) => c.header === timeHeader.current)
      if (time >= 0) parsed.time = time
      parsed.columns = parsed.columns.map((c) => ({ ...c, ...choices.current.get(c.header) }))
      const first = parsed.columns.find((c) => c.selected && c.unit)
      if (!graph && !customUnit.current && first?.unit) setUnit(first.unit)
    }
    setData(parsed)
  }
  async function upload(input: File) {
    load("")
    if (input.size > byteLimit) {
      setData({ error: "size" })
      return
    }
    setReading(true)
    try {
      load(new TextDecoder("utf-8", { fatal: true }).decode(await input.arrayBuffer()))
    } catch {
      // handled-error-expected: unreadable files and invalid UTF-8 are local input errors.
      setData({ error: "file" })
    } finally {
      setReading(false)
    }
  }
  const disabled = save.isPending || reading
  const heading = t(!graph ? "graph.add" : importing ? "graph.addTime" : "graph.edit")
  return (
    <GraphModal
      wide={importing}
      title={heading}
      close={() => {
        if (!disabled) close()
      }}
    >
      <div className="min-h-0 overflow-y-auto [overflow-wrap:anywhere]">
        <fieldset disabled={disabled} className={importing ? "grid min-w-0 gap-5 p-5 md:grid-cols-[minmax(0,1fr)_minmax(0,1.1fr)]" : "min-w-0 p-5"}>
          {importing && (
            <div className="min-w-0 space-y-3">
              <div className="flex flex-wrap items-center gap-3">
                <Input
                  hidden
                  ref={file}
                  type="file"
                  accept=".csv,.tsv,text/csv,text/tab-separated-values"
                  aria-label={t("graph.upload")}
                  onChange={(e) => {
                    const input = e.target.files?.[0]
                    e.target.value = ""
                    if (input) void upload(input)
                  }}
                />
                <Button variant="secondary" size="sm" onClick={() => file.current?.click()}>
                  <span aria-hidden>↥</span>
                  {t("graph.upload")}
                </Button>
                <button type="button" className="text-brand" onClick={() => load(demo ? "" : sample, !demo)}>
                  {t(demo ? "graph.clear" : "graph.sample")}
                </button>
              </div>
              <label className="block space-y-1 text-xs [&_span]:font-semibold">
                <span>{t("graph.paste")}</span>
                <Textarea
                  rows={7}
                  className="font-mono text-xs"
                  readOnly={demo}
                  placeholder={"timestamp,read_ms,write_ms\n2026-01-01T00:00:00-05:00,12,18"}
                  value={raw}
                  onChange={(e) => load(e.target.value)}
                />
              </label>
              <p className="text-xs text-text-secondary">{t("graph.hint")}</p>
              {table && (
                <>
                  <div className="grid grid-cols-[minmax(0,2fr)_minmax(0,1fr)_minmax(0,1.3fr)] gap-2">
                    <label className="block space-y-1 text-xs [&_span]:font-semibold">
                      <span>{t("graph.time")}</span>
                      <Select
                        value={table.time}
                        onChange={(e) => {
                          const time = Number(e.target.value)
                          timeHeader.current = table.columns[time].header
                          setData({ ...table, time })
                        }}
                      >
                        {table.columns.map((c, i) => (
                          <option key={i} value={i}>
                            {c.header}
                          </option>
                        ))}
                      </Select>
                    </label>
                    <label className="block space-y-1 text-xs [&_span]:font-semibold">
                      <span>{t("graph.unit")}</span>
                      <Input
                        readOnly={!!graph}
                        value={unit}
                        maxLength={32}
                        onChange={(e) => {
                          customUnit.current = true
                          setUnit(e.target.value)
                        }}
                      />
                    </label>
                    <label className="block space-y-1 text-xs [&_span]:font-semibold">
                      <span>{t("graph.plot")}</span>
                      <Select value={plot} onChange={(e) => setPlot(e.target.value as Plot)}>
                        <option value="line">{t("graph.line")}</option>
                        <option value="step">{t("graph.step")}</option>
                        <option value="bar">{t("graph.bar")}</option>
                        <option value="scatter">{t("graph.scatter")}</option>
                      </Select>
                    </label>
                  </div>
                  <h3 className="text-xs font-semibold">{t("graph.series")}</h3>
                  {table.columns.map((c, i) => {
                    if (i === table.time) return null
                    const update = (change: Partial<Pick<Column, "name" | "selected">>) => {
                      choices.current.set(c.header, { ...choices.current.get(c.header), ...change })
                      setData({ ...table, columns: table.columns.map((col) => (col === c ? { ...col, ...change } : col)) })
                    }
                    return (
                      <div key={i} className="flex items-center gap-3">
                        <Checkbox
                          aria-label={t("graph.include", { column: c.header })}
                          checked={c.selected}
                          onChange={(e) => update({ selected: e.target.checked })}
                        />
                        <Input
                          aria-label={t("graph.name", { column: c.header })}
                          maxLength={100}
                          value={c.name}
                          onChange={(e) => update({ name: e.target.value })}
                        />
                      </div>
                    )
                  })}
                </>
              )}
              {error && (
                <p role="alert" className="text-danger">
                  {t("graph." + error.error, { row: error.row, column: error.column })}
                </p>
              )}
            </div>
          )}
          <div className={importing ? "min-w-0 space-y-3 rounded border border-border bg-page p-4" : "space-y-3"}>
            {importing && (
              <>
                <div className="flex flex-wrap justify-between gap-2">
                  <h3 className="font-bold">{t("graph.preview")}</h3>
                  <span className="rounded border border-warning-border bg-warning-surface px-2 text-xs text-warning-text">
                    {t(demo ? "graph.demo" : "graph.private")}
                  </span>
                </div>
                {series && table ? (
                  <Card role="group" aria-label={t("graph.preview")}>
                    <GraphPlot markers={markers.filter(validMarker)} series={series} plot={plot} label={t("graph.preview")} />
                    <p className="mt-2 text-xs text-text-secondary">
                      {t("graph.rows", { count: table.rows.length })} · {unit} · UTC
                    </p>
                  </Card>
                ) : (
                  <div className="grid min-h-36 place-content-center text-center text-text-secondary">
                    <svg aria-hidden className="mx-auto mb-3 h-8 w-8" viewBox="0 0 32 32">
                      <path d="M1 16H10L14 3L19 29L23 16H31" fill="none" stroke="currentColor" strokeWidth="2" />
                    </svg>
                    {t("graph.start")}
                  </div>
                )}
              </>
            )}
            <label className="block space-y-1 text-xs [&_span]:font-semibold">
              <span>{t("graph.title")}</span>
              <Input maxLength={200} value={title} placeholder={t("graph.sampleTitle")} onChange={(e) => setTitle(e.target.value)} />
            </label>
            <label className="block space-y-1 text-xs [&_span]:font-semibold">
              <span>{t("graph.caption")}</span>
              <Textarea rows={3} maxLength={4000} value={caption} placeholder={t("graph.notice")} onChange={(e) => setCaption(e.target.value)} />
            </label>
            <label className="block space-y-1 text-xs [&_span]:font-semibold">
              <span>{t("graph.source")}</span>
              <Input maxLength={300} value={source} placeholder={t("graph.origin")} onChange={(e) => setSource(e.target.value)} />
            </label>
            <label className="flex items-center gap-2 text-xs">
              <Checkbox checked={pinned} onChange={(e) => setPinned(e.target.checked)} />
              {t("graph.pin")}
            </label>
            <MarkerEditor markers={markers} change={setMarkers} impact={impact} toggle={setImpact} />
            {graph && (
              <>
                <label className="block space-y-1 text-xs font-semibold">
                  {t("graph.summary")}
                  <Input value={summary} maxLength={300} onChange={(e) => setSummary(e.target.value)} />
                </label>
                {!importing && (
                  <>
                    <details>
                      <summary className="cursor-pointer text-brand">{t("graph.configure")}</summary>
                      <div className="my-2 flex gap-3">
                        <label>
                          {t("graph.unit")}
                          <Input maxLength={32} value={unit} onChange={(e) => setUnit(e.target.value)} />
                        </label>
                        <label>
                          {t("graph.plot")}
                          <Select value={plot} onChange={(e) => setPlot(e.target.value as Plot)}>
                            <option value="line">{t("graph.line")}</option>
                            <option value="step">{t("graph.step")}</option>
                            <option value="bar">{t("graph.bar")}</option>
                            <option value="scatter">{t("graph.scatter")}</option>
                          </Select>
                        </label>
                      </div>
                      {existing.map((line, i) => (
                        <div className="my-2 flex items-center gap-3" key={i}>
                          <Checkbox
                            aria-label={t("graph.include", { column: graph.series[i].name })}
                            checked={line.selected}
                            onChange={(e) => setExisting(existing.map((l) => (l === line ? { ...l, selected: e.target.checked } : l)))}
                          />
                          <Input
                            maxLength={100}
                            aria-label={t("graph.name", { column: graph.series[i].name })}
                            value={line.name}
                            onChange={(e) => setExisting(existing.map((l) => (l === line ? { ...l, name: e.target.value } : l)))}
                          />
                        </div>
                      ))}
                    </details>
                    {error && (
                      <p role="alert" className="text-danger">
                        {t("graph." + error.error)}
                      </p>
                    )}
                    <p>{t("graph.addHelp")}</p>
                    <Button variant="secondary" size="sm" onClick={() => setImporting(true)}>
                      {t("graph.addSeries")}
                    </Button>
                  </>
                )}
              </>
            )}
          </div>
        </fieldset>
      </div>
      <footer className="flex flex-wrap items-center justify-end gap-3 border-t border-border px-5 py-4">
        <p className="mr-auto basis-full sm:flex-1 text-xs text-text-secondary">{t(demo ? "graph.demoHelp" : graph ? "graph.editHelp" : "graph.help")}</p>
        <PublishError error={save.error} id={graph?.id} />
        <Button
          variant="secondary"
          size="sm"
          disabled={disabled}
          onClick={() => {
            if (graph && importing) {
              load("")
              setImporting(false)
            } else close()
          }}
        >
          {t("cancel")}
        </Button>
        <Button
          size="sm"
          disabled={disabled || !markers.every(validMarker) || !series || demo || !unit.trim() || !title.trim() || !caption.trim()}
          onClick={submit}
        >
          {graph ? t(importing ? "graph.saveNew" : "graph.save", { version: graph.version + 1 }) : t("graph.add")}
        </Button>
      </footer>
    </GraphModal>
  )
}
