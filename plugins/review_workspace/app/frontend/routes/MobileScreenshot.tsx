import type { JobVisualEvidence } from "@app/api/jobs"
import { useT } from "@app/hooks/useT"
import { useLayoutEffect, useRef, useState } from "react"

const fitted = { scale: 1, x: 0, y: 0 }
const maxScale = 8

function contact(touches: TouchList) {
  const a = touches[0]
  const b = touches[1] ?? a
  return {
    x: (a.clientX + b.clientX) / 2,
    y: (a.clientY + b.clientY) / 2,
    distance: Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY)
  }
}

function constrain(offset: number, size: number, frame: number) {
  const limit = Math.max(0, (size - frame) / 2)
  return Math.max(-limit, Math.min(limit, offset))
}

type Props = {
  active: boolean
  screenshot: JobVisualEvidence
  onDetails: () => void
}

export function MobileScreenshot({ active, screenshot, onDetails }: Props) {
  const { t } = useT("review_workspace")
  const button = useRef<HTMLButtonElement>(null)
  const thumbnail = useRef<HTMLImageElement>(null)
  const suppressClick = useRef(false)
  const resetZoom = useRef<() => void>()
  const [view, setView] = useState(fitted)
  const [ready, setReady] = useState(false)
  const zoomed = view.scale > 1
  const url = screenshot.image_url ?? screenshot.original_url

  useLayoutEffect(() => {
    const frame = button.current
    const image = thumbnail.current
    if (!active || !frame || !image) return

    let current = fitted
    let previous: ReturnType<typeof contact> | undefined
    function reset() {
      previous = undefined
      current = fitted
      setView(fitted)
      setReady(false)
    }
    reset()
    resetZoom.current = reset
    suppressClick.current = false
    function claim(event: TouchEvent) {
      if (event.cancelable) event.preventDefault()
      event.stopPropagation()
      suppressClick.current = true
    }
    function start(event: TouchEvent) {
      const touches = event.targetTouches
      if (touches.length === 1) suppressClick.current = false
      if (touches.length < 2 && current.scale === 1) return
      claim(event)
      previous = contact(touches)
    }
    function end(event: TouchEvent) {
      if (!previous) return
      claim(event)
      // Rebase on whichever finger remains so lifting either finger never jumps.
      previous = event.type === "touchcancel" || !event.targetTouches.length ? undefined : contact(event.targetTouches)
    }
    const move = (event: TouchEvent) => {
      if (!previous || !event.targetTouches.length) return
      claim(event)
      const before = previous
      const next = contact(event.targetTouches)
      previous = next
      const ratio = before.distance ? next.distance / before.distance : 1
      const scale = Math.max(1, Math.min(maxScale, current.scale * ratio))
      const rect = frame.getBoundingClientRect()
      const { naturalWidth, naturalHeight } = image
      if (!naturalWidth || !naturalHeight || !rect.width || !rect.height) return
      const fit = Math.min(rect.width / naturalWidth, rect.height / naturalHeight)
      // Keep the image point under the old midpoint under the new one.
      const factor = scale / current.scale
      const cx = rect.left + rect.width / 2
      const cy = rect.top + rect.height / 2
      current =
        scale === 1
          ? fitted
          : {
              scale,
              x: constrain(next.x - cx - (before.x - cx - current.x) * factor, naturalWidth * fit * scale, rect.width),
              y: constrain(next.y - cy - (before.y - cy - current.y) * factor, naturalHeight * fit * scale, rect.height)
            }
      if (scale === 1) setReady(false)
      setView(current)
    }

    // React delegates passive touch events. Cancel only gestures owned by this frame.
    frame.addEventListener("touchstart", start, { passive: false })
    frame.addEventListener("touchmove", move, { passive: false })
    frame.addEventListener("touchend", end, { passive: false })
    frame.addEventListener("touchcancel", end)
    window.addEventListener("resize", reset)
    const observer = typeof ResizeObserver === "undefined" ? null : new ResizeObserver(reset)
    observer?.observe(frame)
    return () => {
      observer?.disconnect()
      window.removeEventListener("resize", reset)
      frame.removeEventListener("touchstart", start)
      frame.removeEventListener("touchmove", move)
      frame.removeEventListener("touchend", end)
      frame.removeEventListener("touchcancel", end)
    }
  }, [active])

  const transform = active && zoomed ? `translate(${view.x}px, ${view.y}px) scale(${view.scale})` : undefined
  return (
    <div className="relative flex w-full shrink-0 snap-center overflow-clip">
      <button
        className="relative block min-h-11 w-full min-w-0 select-none"
        ref={button}
        onPointerDown={(event) => {
          if (event.pointerType !== "touch") suppressClick.current = false
        }}
        style={{ touchAction: transform ? "none" : "pan-x pan-y" }}
        onClick={(event) => {
          if (!transform && (!suppressClick.current || event.detail === 0)) onDetails()
        }}
        type="button"
      >
        <img
          alt={screenshot.page?.title || screenshot.page?.path || t("visual_evidence")}
          className="pointer-events-none max-h-[42dvh] w-full object-contain"
          ref={thumbnail}
          style={{ transform, opacity: transform && ready ? 0 : 1 }}
          src={screenshot.thumbnail_url}
        />
        {transform && (
          <img
            alt=""
            className="pointer-events-none absolute inset-0 h-full w-full object-contain"
            onLoad={() => setReady(true)}
            onError={() => setReady(false)}
            src={url}
            style={{ transform, opacity: ready ? 1 : 0 }}
          />
        )}
      </button>
      {transform && (
        <button
          className="absolute right-2 top-2 min-h-11 rounded-lg border border-border bg-surface px-3 text-sm text-text shadow-sm"
          onClick={() => resetZoom.current?.()}
          type="button"
        >
          {t("reset_zoom")}
        </button>
      )}
    </div>
  )
}
