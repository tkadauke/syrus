type HapticsHandler = { postMessage: (message: Record<string, string | number>) => void }

function handler(): HapticsHandler | undefined {
  const host = window as typeof window & { webkit?: { messageHandlers?: { syrusHaptics?: HapticsHandler } } }
  return host.webkit?.messageHandlers?.syrusHaptics
}

export const REVIEW_DRAG_HAPTIC_INCREMENT = 24

export function beginReviewDragHaptics(gestureId: string, increment = REVIEW_DRAG_HAPTIC_INCREMENT) {
  if (window.matchMedia?.("(prefers-reduced-motion: reduce)").matches) return
  handler()?.postMessage({ type: "begin", gestureId, increment })
}

export function moveReviewDragHaptics(gestureId: string, distance: number) {
  if (!Number.isFinite(distance)) return
  handler()?.postMessage({ type: "move", gestureId, distance })
}

export function commitReviewDragHaptics(gestureId: string) {
  handler()?.postMessage({ type: "commit", gestureId })
}

export function cancelReviewDragHaptics(gestureId: string) {
  handler()?.postMessage({ type: "cancel", gestureId })
}
