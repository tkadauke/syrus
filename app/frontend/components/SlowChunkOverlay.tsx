import { useId } from "react"
import { Modal } from "./Modal"
import { useT } from "../hooks/useT"
import { useSlowChunkDemand } from "../lib/useSlowChunkDemand"

/**
 * Blocking overlay shown while an on-demand chunk load has been pending past
 * the slow threshold. It cannot be dismissed (there is nothing to cancel) and
 * disappears when no demand is outstanding, including when the load rejects.
 * Follows the Modal primitive's portal/backdrop conventions but renders an
 * `alertdialog` with no close affordances.
 */
function noop() {}

export function SlowChunkOverlay() {
  const { t } = useT()
  const { slow, progress } = useSlowChunkDemand()
  const titleId = useId()
  const descriptionId = useId()
  if (!slow) return null

  return (
    <Modal
      backdropClassName="fixed inset-0 z-[100] flex items-center justify-center bg-black/50 p-4"
      closeOnBackdropClick={false}
      closeOnEscape={false}
      // The html2canvas chunk can itself be the slow demand. Excluding this
      // transient app chrome keeps a capture from preserving (or racing) the
      // progress UI that exists only while the capture code downloads.
      ignoreForScreenshotCapture
      labelledBy={titleId}
      onClose={noop}
      open
    >
      <div aria-describedby={descriptionId} data-testid="slow-chunk-overlay" role="alert">
        <div className="flex items-center gap-3">
          <span
            aria-hidden="true"
            className="h-5 w-5 shrink-0 animate-spin rounded-full border-2 border-current border-t-transparent"
            data-testid="slow-chunk-spinner"
          />
          <h2 className="text-base font-semibold" id={titleId}>
            {t("slow_chunk.title")}
          </h2>
        </div>
        <p className="mt-3 text-sm" id={descriptionId}>
          {t("slow_chunk.description")}
        </p>
        <div
          aria-label={t("slow_chunk.progress_label")}
          aria-valuemax={progress ? progress.total : undefined}
          aria-valuemin={progress ? 0 : undefined}
          aria-valuenow={progress ? progress.done : undefined}
          className="mt-4 h-2 w-full overflow-hidden rounded-full bg-black/10"
          role="progressbar"
        >
          <div
            className={progress ? "h-full bg-current transition-[width]" : "h-full w-1/3 animate-pulse bg-current"}
            data-testid="slow-chunk-bar"
            style={progress ? { width: `${(progress.done / progress.total) * 100}%` } : undefined}
          />
        </div>
      </div>
    </Modal>
  )
}
