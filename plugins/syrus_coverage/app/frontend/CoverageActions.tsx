import { Modal } from "@app/components/Modal"
import { useState } from "react"
import { useT } from "@app/hooks/useT"
import { getJson } from "@app/api/client"
import type { CoverageArtifact, WorkflowCoverageHitMapPayload } from "@app/api/jobs"
import { Panel } from "./actions/report"
import CoverageCard from "./ui_slots/CoverageCard"

export function CoverageActions({ workflowId, revision, coverage }: { workflowId: number; revision: string; coverage: CoverageArtifact }) {
  const { t } = useT("syrus_coverage")
  const [preview, setPreview] = useState(false)
  const [lines, setLines] = useState<{ file: string; numbers: string[] }>()
  const group = t("commands.test")
  const options = Object.keys(coverage.files ?? {}).map((file) => ({
    id: file,
    label: file,
    run: async (signal: AbortSignal) => {
      const query = new URLSearchParams({ file, revision })
      const map = await getJson<WorkflowCoverageHitMapPayload>(`/api/v1/app/workflows/${workflowId}/coverage_hit_map?${query}`, { signal })
      if (signal.aborted || map.file !== file || !map.hit_map_attached || !Object.keys(map.lines).length) return false
      setLines({ file, numbers: Object.keys(map.lines).filter((n) => map.lines[n] === 0) })
    }
  }))
  return (
    <>
      <Panel
        id={String(workflowId)}
        revision={revision}
        title={t("commands.actions")}
        error={t("commands.error")}
        items={[
          { key: "preview", inventory: 712, group, label: t("commands.preview"), flow: "direct", run: () => setPreview(true) },
          {
            key: "uncovered",
            inventory: 713,
            group,
            label: t("commands.uncovered"),
            flow: "picker",
            options,
            disabled: coverage.hit_map_attached && options.length ? undefined : t("commands.noMap")
          }
        ]}
      />
      <Modal open={preview} onClose={() => setPreview(false)} className="max-h-[85vh] w-full max-w-3xl overflow-auto" label={t("commands.preview")}>
        <div className="mx-auto max-w-3xl rounded-xl bg-surface p-4">
          <button type="button" className="text-brand" onClick={() => setPreview(false)}>
            {t("common:close")}
          </button>
          <CoverageCard coverage={coverage} />
        </div>
      </Modal>
      {lines && (
        <section className="my-2 break-words rounded border border-border p-3 text-sm">
          <button type="button" className="float-right text-brand" onClick={() => setLines(undefined)}>
            {t("common:close")}
          </button>
          <strong>{lines.file}</strong>
          <p>{t("commands.uncovered")}</p>
          {lines.numbers.length
            ? lines.numbers.map((n) => (
                <mark className="mr-2 inline-block px-1 font-mono" key={n}>
                  {n}
                </mark>
              ))
            : t("commands.none")}
        </section>
      )}
    </>
  )
}
