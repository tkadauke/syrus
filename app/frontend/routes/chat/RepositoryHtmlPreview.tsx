import { useMutation, useQuery } from "@tanstack/react-query"
import { useEffect, useRef, useState, type ReactNode } from "react"
import {
  endPreviewViewerSession,
  fetchChatPreviewPanelAccessToken,
  openCodingHtmlPreview,
  type PreviewExecutionMode,
  type PreviewPanelPayload
} from "../../api/chats"
import { ApiError } from "../../api/client"
import { Button } from "../../components/Button"
import { PanelMessage } from "../../components/PanelMessage"
import { useT } from "../../hooks/useT"
import { PreviewBlockedResourceNotice, PreviewCapabilityPrompt } from "./PreviewCapabilityPrompt"
import { supportsBrokeredNavigation, usePreviewBroker } from "./usePreviewBroker"

function newViewerId() {
  const bytes = new Uint8Array(8)
  crypto.getRandomValues(bytes)
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("")
}

// A checked-in HTML file rendered by the shared preview engine: an isolated
// origin per session, an execution policy that comes from the server, and the
// capability broker for interactive mode. Everything on this component's
// toolbar is trusted chrome rendered outside the frame, so the page cannot
// draw over, read or click the mode badge or the capability prompt.
//
// The parent keys this component by file + selected ref, so a different file or
// a moved ref mounts a fresh component (new snapshot, new token, new origin)
// and a temporary mode override never outlives the preview it was chosen for.
export function RepositoryHtmlPreview({
  openPath,
  filePath,
  gitRef,
  endSessionOnUnmount = false,
  onRevision,
  toolbarExtra
}: {
  openPath: string
  filePath: string
  gitRef: string | null
  // Closing a popup ends the preview session: pending capability requests are
  // cancelled and session-only grants stop being honored.
  endSessionOnUnmount?: boolean
  onRevision?: (revision: string | null) => void
  toolbarExtra?: ReactNode
}) {
  const { t } = useT("chat")
  // The mode the user picked from the "ask" prompt; sent with the snapshot request.
  const [chosenMode, setChosenMode] = useState<PreviewExecutionMode | null>(null)
  const interactiveAvailable = supportsBrokeredNavigation()

  const snapshot = useQuery({
    queryKey: ["repository_html_preview", openPath, filePath, gitRef, chosenMode],
    queryFn: () => openCodingHtmlPreview(openPath, filePath, gitRef, chosenMode),
    staleTime: Infinity,
    gcTime: endSessionOnUnmount ? 0 : undefined,
    retry: false
  })

  const askRequired = snapshot.error instanceof ApiError && snapshot.error.code === "preview_mode_required"
  const data = snapshot.data
  const revision = data?.revision ?? null
  useEffect(() => {
    onRevision?.(revision)
  }, [onRevision, revision])

  if (askRequired && !chosenMode) {
    return (
      <div className="space-y-2 px-4 py-3 text-sm" data-testid="repository-html-preview-ask" role="group" aria-label={t("html_preview_ask_title")}>
        <p className="font-medium text-text-primary">{t("html_preview_ask_title")}</p>
        <p className="text-xs text-text-secondary">{t("html_preview_ask_body")}</p>
        <div className="flex flex-wrap gap-2">
          <Button onClick={() => setChosenMode("static")} size="sm" type="button" variant="secondary">
            {t("html_preview_ask_static")}
          </Button>
          <Button
            disabled={!interactiveAvailable}
            onClick={() => setChosenMode("interactive")}
            size="sm"
            title={interactiveAvailable ? undefined : t("preview_mode_unsupported")}
            type="button"
          >
            {t("html_preview_ask_interactive")}
          </Button>
        </div>
      </div>
    )
  }

  if (snapshot.isPending || (!data && !snapshot.isError)) {
    return <PanelMessage>{t("html_preview_loading")}</PanelMessage>
  }

  if (snapshot.isError || !data) {
    return <PanelMessage tone="error">{errorText(snapshot.error, t)}</PanelMessage>
  }

  return (
    <HtmlPreviewFrame
      endSessionOnUnmount={endSessionOnUnmount}
      frameTitle={t("html_preview_frame_title", { path: filePath })}
      modeSource={chosenMode ? "override" : data.mode_source}
      onReload={() => snapshot.refetch()}
      panel={data.panel}
      revision={data.revision}
      skippedCount={data.skipped.length}
      toolbarExtra={toolbarExtra}
      truncated={data.truncated}
      versionId={data.version_id}
      defaultMode={data.execution_mode}
    />
  )
}

// The shared, trusted frame chrome around one preview panel version: mode
// badge and switch, reload, capability prompt, and the isolated iframe. Both
// checked-in repository files and preview-panel mockups opened from chat render
// through here, so they share one policy and one broker.
export function HtmlPreviewFrame({
  panel,
  versionId,
  defaultMode,
  modeSource: initialModeSource,
  revision,
  frameTitle,
  skippedCount = 0,
  truncated = false,
  onReload,
  endSessionOnUnmount = false,
  toolbarExtra,
  entryPath
}: {
  panel: PreviewPanelPayload
  versionId: number
  defaultMode: PreviewExecutionMode
  modeSource: "default" | "override"
  revision: string | null
  frameTitle: string
  skippedCount?: number
  truncated?: boolean
  onReload: () => Promise<unknown>
  endSessionOnUnmount?: boolean
  toolbarExtra?: ReactNode
  // Open this file of the version instead of its entry file.
  entryPath?: string | null
}) {
  const { t } = useT("chat")
  // A temporary switch made after the preview opened; it affects this preview only.
  const [override, setOverride] = useState<PreviewExecutionMode | null>(null)
  const [viewerId] = useState(newViewerId)
  const [reloadNonce, setReloadNonce] = useState(0)
  const frameRef = useRef<HTMLIFrameElement | null>(null)
  const interactiveAvailable = supportsBrokeredNavigation()

  const requestedMode: PreviewExecutionMode = override ?? defaultMode
  // Interactive previews need a browser that can observe the frame's own
  // navigations; without it the chrome fails closed to static.
  const mode: PreviewExecutionMode = requestedMode === "interactive" && !interactiveAvailable ? "static" : requestedMode
  const modeSource = override ? "override" : initialModeSource

  const accessToken = useQuery({
    // A new session id (reloadNonce) is the only way to change what a frame may
    // do, so a switch or a granted capability always means a fresh token.
    queryKey: ["repository_html_preview_token", panel.id, versionId, mode, viewerId, reloadNonce],
    queryFn: () => fetchChatPreviewPanelAccessToken(panel.app_token_path, versionId, mode, viewerId),
    staleTime: Infinity,
    gcTime: endSessionOnUnmount ? 0 : undefined,
    retry: false
  })
  const token = accessToken.data?.token ?? null
  const broker = usePreviewBroker({
    enabled: mode === "interactive",
    token,
    frameRef,
    reloadFrame: () => setReloadNonce((nonce) => nonce + 1)
  })

  // Closing the popup unmounts this component: the broker's cleanup cancels
  // pending capability requests, and this expires the viewer's session-only
  // (and unused once) grants on the server. A new popup gets a new viewer id.
  useEffect(() => {
    if (!endSessionOnUnmount) return
    return () => {
      void endPreviewViewerSession(viewerId).catch(() => {
        // handled-error-expected: the session is also bounded by the token expiry, so a failed best-effort revoke is not actionable.
      })
    }
  }, [endSessionOnUnmount, viewerId])

  const reload = useMutation({
    mutationFn: () => onReload(),
    onSuccess: () => setReloadNonce((nonce) => nonce + 1)
  })

  // The session origin serves the entry file at its root, so relative assets
  // resolve inside the jailed preview root.
  const frameUrl = accessToken.data ? sessionUrl(accessToken.data.url, accessToken.data.token, mode, versionId, entryPath) : null
  const sandbox = panel.execution_modes?.[mode] ?? (mode === "static" ? "" : "allow-scripts")
  const next: PreviewExecutionMode = mode === "interactive" ? "static" : "interactive"

  return (
    <div className="flex h-full min-h-0 flex-col" data-testid="repository-html-preview">
      <div className="flex flex-wrap items-center gap-2 border-b border-border px-2 py-1.5">
        <span
          className={`rounded px-2 py-0.5 text-xs font-medium ${mode === "interactive" ? "bg-warning-bg text-warning-text" : "bg-surface-raised text-text-secondary"}`}
          data-mode={mode}
          data-testid="repository-html-preview-mode-badge"
          role="status"
        >
          {t(mode === "interactive" ? "html_preview_badge_interactive" : "html_preview_badge_static")}
          <span className="ml-1 font-normal opacity-80">({t(modeSource === "override" ? "html_preview_source_override" : "html_preview_source_default")})</span>
        </span>
        <Button
          disabled={next === "interactive" && !interactiveAvailable}
          onClick={() => setOverride(next)}
          size="sm"
          title={next === "interactive" && !interactiveAvailable ? t("preview_mode_unsupported") : undefined}
          type="button"
          variant="secondary"
        >
          {t(next === "interactive" ? "html_preview_switch_to_interactive" : "html_preview_switch_to_static")}
        </Button>
        <Button disabled={reload.isPending} onClick={() => reload.mutate()} size="sm" type="button" variant="secondary">
          {t("html_preview_reload")}
        </Button>
        {revision ? (
          <span className="min-w-0 truncate font-mono text-xs text-text-secondary" title={revision}>
            {revision.slice(0, 12)}
          </span>
        ) : null}
        {toolbarExtra}
      </div>
      {truncated || skippedCount > 0 ? (
        <p
          className="border-b border-border bg-surface-raised px-3 py-1 text-xs text-text-secondary"
          data-testid="repository-html-preview-skipped"
          role="status"
        >
          {t("html_preview_skipped", { count: skippedCount })}
        </p>
      ) : null}
      {broker.broker && broker.state.prompt ? (
        <PreviewCapabilityPrompt broker={broker.broker} prompt={broker.state.prompt} queued={broker.state.queued} />
      ) : null}
      {broker.broker
        ? broker.state.notices.map((notice) => <PreviewBlockedResourceNotice broker={broker.broker!} key={notice.origin} notice={notice} />)
        : null}
      {frameUrl ? (
        // Never add allow-same-origin: with allow-scripts it would let framed
        // content reach this application's origin.
        <iframe
          allow={accessToken.data?.allow || undefined}
          className="h-full min-h-0 w-full flex-1 border-0 bg-white"
          key={frameUrl}
          ref={frameRef}
          referrerPolicy="no-referrer"
          sandbox={sandbox}
          src={frameUrl}
          title={frameTitle}
        />
      ) : accessToken.isError ? (
        <PanelMessage tone="error">{t("preview_access_denied")}</PanelMessage>
      ) : (
        <PanelMessage>{t("preview_access_pending")}</PanelMessage>
      )}
    </div>
  )
}

function sessionUrl(base: string, token: string, mode: PreviewExecutionMode, versionId: number, entryPath?: string | null) {
  const url = new URL(base)
  if (entryPath) url.pathname = `/${entryPath.split("/").map(encodeURIComponent).join("/")}`
  url.searchParams.set("mode", mode)
  url.searchParams.set("v", String(versionId))
  url.searchParams.set("token", token)
  return url.toString()
}

export function errorText(error: unknown, t: (key: string) => string) {
  if (error instanceof ApiError) {
    if (error.status === 404) return t("html_preview_not_found")
    if (error.code === "relay_unavailable") return t("html_preview_relay_unavailable")
    if (error.status === 413) return t("html_preview_too_large")
    if (error.status === 403) return t("html_preview_forbidden")
  }
  return t("html_preview_error")
}
