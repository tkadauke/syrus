import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { useT } from "@app/hooks/useT"
import { validMarker, type Marker, type Milestone, type WindowRange } from "./graphData"

export function MarkerEditor({
  markers,
  change,
  impact,
  toggle
}: {
  markers: Marker[]
  change: (items: Marker[]) => void
  impact: boolean
  toggle: (value: boolean) => void
}) {
  const { t } = useT("incidents")
  return (
    <details className="text-xs">
      <summary className="cursor-pointer py-1 text-brand">{t("graph.overlays")}</summary>
      <label className="my-2 flex items-center gap-2">
        <Checkbox checked={impact} onChange={(e) => toggle(e.target.checked)} />
        {t("graph.auto")}
      </label>
      {markers.map((marker, i) => {
        const update = (patch: Partial<Marker>) => change(markers.map((m) => (m === marker ? { ...m, ...patch } : m)))
        return (
          <div key={i} className="my-2 grid gap-2 rounded border border-border p-2">
            <Select aria-label={t("graph.kind")} value={marker.kind} onChange={(e) => update({ kind: e.target.value as Marker["kind"] })}>
              <option value="event">{t("eventLabel")}</option>
              <option value="deployment">{t("graph.deployment")}</option>
            </Select>
            <label>
              {t("graph.label")}
              <Input maxLength={100} value={marker.label} onChange={(e) => update({ label: e.target.value })} />
            </label>
            <label>
              {t("graph.at")}
              <Input placeholder={t("graph.startExample")} value={marker.at} onChange={(e) => update({ at: e.target.value })} />
            </label>
            <label>
              {t("graph.until")}
              <Input placeholder={t("graph.endExample")} value={marker.end ?? ""} onChange={(e) => update({ end: e.target.value || undefined })} />
            </label>
            {!validMarker(marker) && <p className="text-danger">{t("graph.invalidMarker")}</p>}
            <button type="button" className="justify-self-end text-brand" onClick={() => change(markers.filter((m) => m !== marker))}>
              {t("graph.remove")}
            </button>
          </div>
        )
      })}
      <button
        className="py-1 text-brand"
        type="button"
        disabled={markers.length >= 20}
        onClick={() => change([...markers, { kind: "event", at: "", label: "" }])}
      >
        ＋ {t("graph.marker")}
      </button>
    </details>
  )
}

export function useMarkers(items: (Marker | Milestone)[], { start, end }: WindowRange) {
  const { t } = useT("incidents")
  const names = {
    event: t("eventLabel"),
    deployment: t("graph.deployment"),
    started_at: t("impact"),
    detected_at: t("fields.detected_at"),
    mitigated_at: t("mitigated"),
    impact_ended_at: t("fields.impact_ended_at")
  }
  return items
    .flatMap((item) => {
      const stamp = Date.parse(item.at),
        finish = item.end ? Date.parse(item.end) : stamp
      if (!Number.isFinite(stamp) || !Number.isFinite(finish) || finish < stamp || finish < start || stamp > end) return []
      const pending = "pending" in item && item.pending
      const label = [pending && t("pending"), names[item.kind], "label" in item && item.label].filter(Boolean).join(" · ")
      const time = new Date(stamp).toISOString()
      const description = label + " · " + time + (item.end ? " – " + new Date(finish).toISOString() : "")
      return [
        {
          stamp,
          finish,
          label,
          description,
          pending,
          color: pending ? "text-text-secondary" : item.kind === "deployment" ? "text-info" : item.kind === "event" ? "text-brand" : "text-warning"
        }
      ]
    })
    .sort((a, b) => a.stamp - b.stamp)
}

// Only visible labels reserve space. Split the gap when the final label
// points left toward its neighbor, leaving both timestamps unobstructed.
export function markerLabels(annotations: ReturnType<typeof useMarkers>, position: (stamp: number) => number) {
  const selected: { marker: (typeof annotations)[number]; at: number }[] = []
  for (const marker of annotations) {
    const at = position(marker.stamp)
    if (!selected.length || at - selected[selected.length - 1].at >= 25) selected.push({ marker, at })
  }
  return selected.map(({ marker, at }, i) => {
    const previous = selected[i - 1],
      next = selected[i + 1]
    const right = at > 75
    const space = right ? (previous ? (at - previous.at) / 2 : at) : next ? (next.at - at) / (next.at > 75 ? 2 : 1) : 100 - at
    return { marker, style: { [right ? "right" : "left"]: (right ? 100 - at : at) + "%", maxWidth: `calc(${space}% - 4px)` } }
  })
}
