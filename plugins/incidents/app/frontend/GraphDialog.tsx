import { useMemo, useRef, useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card } from "@app/components/Card"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Modal } from "@app/components/Modal"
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

export function GraphDialog({ endpoint, audience, close }: { endpoint: string; audience: string; close: () => void }) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const file = useRef<HTMLInputElement>(null)
  const [reading, setReading] = useState(false)
  const [raw, setRaw] = useState("")
  const [demo, setDemo] = useState(false)
  const [data, setData] = useState<Table | Problem>()
  // Keep only user overrides, independent of transient CSV parse failures.
  const choices = useRef(new Map<string, Partial<Pick<Column, "name" | "selected">>>())
  const timeHeader = useRef<string | undefined>(undefined)
  const customUnit = useRef(false)
  const [title, setTitle] = useState("")
  const [caption, setCaption] = useState("")
  const [source, setSource] = useState("")
  const [unit, setUnit] = useState("ms")
  const [plot, setPlot] = useState<Plot>("line")
  const table = data && "columns" in data ? data : undefined
  const result = useMemo(() => (table ? preview(table, unit.trim()) : undefined), [table, unit])
  const error = data && "error" in data ? data : result && !Array.isArray(result) ? result : undefined
  const series = Array.isArray(result) ? result : undefined
  const save = useMutation({
    mutationFn: () =>
      postJson(endpoint, { payload: { audience, title, caption, source: source.trim() || t("graph.local"), plot, unit: unit.trim(), series, sample: demo } }),
    onSuccess: () => {
      close()
      void client.invalidateQueries({ queryKey: ["incidents"] })
    },
    onError: () => {
      void client.invalidateQueries({ queryKey: ["incidents", "graphs"] })
    },
    retry: false,
    gcTime: 0
  })
  function load(value: string, example = false) {
    save.reset()
    if (demo || example) {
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
      if (!customUnit.current && first?.unit) setUnit(first.unit)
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
  return (
    <Modal
      open
      label={t("graph.add")}
      onClose={() => {
        if (!disabled) close()
      }}
      className="flex max-h-[94dvh] w-full max-w-[970px] flex-col rounded-lg bg-surface text-sm text-text-primary shadow-lg"
    >
      <header className="flex items-center justify-between border-b border-border px-5 py-3">
        <h2 className="text-lg font-bold">{t("graph.add")}</h2>
        <button type="button" disabled={disabled} className="p-1 text-text-secondary" aria-label={t("close")} onClick={close}>
          ×
        </button>
      </header>
      <div className="min-h-0 overflow-y-auto [overflow-wrap:anywhere]">
        <fieldset disabled={disabled} className="grid min-w-0 gap-5 p-5 md:grid-cols-[minmax(0,1fr)_minmax(0,1.1fr)]">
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
          <div className="min-w-0 space-y-3 rounded border border-border bg-page p-4">
            <div className="flex flex-wrap justify-between gap-2">
              <h3 className="font-bold">{t("graph.preview")}</h3>
              <span className="rounded border border-warning-border bg-warning-surface px-2 text-xs text-warning-text">
                {t(demo ? "graph.demo" : "graph.private")}
              </span>
            </div>
            {series && table ? (
              <Card role="group" aria-label={t("graph.preview")}>
                <GraphPlot series={series} plot={plot} label={t("graph.preview")} />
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
          </div>
        </fieldset>
      </div>
      <footer className="flex flex-wrap items-center justify-end gap-3 border-t border-border px-5 py-4">
        <p className="mr-auto basis-full sm:flex-1 text-xs text-text-secondary">{t(demo ? "graph.demoHelp" : "graph.help")}</p>
        {save.isError && (
          <p role="alert" className="text-danger">
            {t("graph.failed")}
          </p>
        )}
        <Button variant="secondary" size="sm" disabled={disabled} onClick={close}>
          {t("cancel")}
        </Button>
        <Button size="sm" disabled={disabled || !series || demo || !title.trim() || !caption.trim()} onClick={() => save.mutate()}>
          {t("graph.add")}
        </Button>
      </footer>
    </Modal>
  )
}
