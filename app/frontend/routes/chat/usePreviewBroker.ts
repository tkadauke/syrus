import { useEffect, useRef, useState, type RefObject } from "react"
import { PreviewBroker, type PreviewBrokerEffects, type PreviewBrokerState } from "./previewBroker"

// Interactive previews are only mounted where the embedder can observe the
// frame's own navigations (the Navigation API inside the frame, which shares
// this browser). Without it a script could self-navigate to any sibling under
// the preview base domain, which the wildcard frame-src cannot exclude, so the
// trusted chrome falls back to static rather than trusting the frame.
export function supportsBrokeredNavigation(win: { navigation?: unknown } = window): boolean {
  const nav = win.navigation as { addEventListener?: unknown; removeEventListener?: unknown } | null | undefined
  // Must match what the frame bootstrap needs: a callable addEventListener.
  return (
    typeof nav === "object" &&
    nav !== null &&
    typeof nav.addEventListener === "function" &&
    typeof nav.removeEventListener === "function"
  )
}

const IDLE: PreviewBrokerState = { prompt: null, queued: 0, notices: [] }

export function browserPreviewEffects(reloadFrame: () => void): PreviewBrokerEffects {
  return {
    // noopener + noreferrer: the destination never gets a handle on Syrus.
    openExternal: (url) => void window.open(url, "_blank", "noopener,noreferrer"),
    download: ({ filename, blob, dataUrl }) => {
      const href = blob ? URL.createObjectURL(blob) : (dataUrl ?? "")
      if (!href) return
      const link = document.createElement("a")
      link.href = href
      link.download = filename
      link.rel = "noopener"
      document.body.appendChild(link)
      link.click()
      link.remove()
      if (blob) setTimeout(() => URL.revokeObjectURL(href), 10_000)
    },
    writeClipboard: (text) => navigator.clipboard.writeText(text),
    readClipboard: () => navigator.clipboard.readText(),
    reloadFrame
  }
}

// Wires one preview iframe to a PreviewBroker. Interactive sessions only:
// with `enabled` false (static mode, no token yet) nothing listens at all, so
// a static preview has no channel to ask on and no way to be answered.
export function usePreviewBroker({
  enabled,
  token,
  frameRef,
  reloadFrame
}: {
  enabled: boolean
  token: string | null
  frameRef: RefObject<HTMLIFrameElement | null>
  reloadFrame: () => void
}) {
  const [state, setState] = useState<PreviewBrokerState>(IDLE)
  const [broker, setBroker] = useState<PreviewBroker | null>(null)
  const reloadRef = useRef(reloadFrame)
  reloadRef.current = reloadFrame

  useEffect(() => {
    if (!enabled || !token) return
    const instance = new PreviewBroker({
      getFrame: () => frameRef.current?.contentWindow ?? null,
      token,
      effects: browserPreviewEffects(() => reloadRef.current()),
      onChange: setState
    })
    window.addEventListener("message", instance.handleMessage)
    setBroker(instance)
    return () => {
      window.removeEventListener("message", instance.handleMessage)
      instance.destroy()
      setBroker(null)
      setState(IDLE)
    }
  }, [enabled, token, frameRef])

  return { state: enabled && token ? state : IDLE, broker }
}
