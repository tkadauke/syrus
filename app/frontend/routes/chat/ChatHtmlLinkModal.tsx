import { useQuery } from "@tanstack/react-query"
import { useCallback, useState } from "react"
import { chatPreviewPanelFileUrl, fetchPreviewPanelHistory, sourceFileUrl, type ChatPayload } from "../../api/chats"
import { buttonClasses } from "../../components/Button"
import { CloseIcon } from "../../components/CloseIcon"
import { Modal } from "../../components/Modal"
import { PanelMessage } from "../../components/PanelMessage"
import { useT } from "../../hooks/useT"
import type { ChatHtmlLink } from "./chatHtmlLinks"
import { errorText, HtmlPreviewFrame, RepositoryHtmlPreview } from "./RepositoryHtmlPreview"
import { supportsBrokeredNavigation } from "./usePreviewBroker"

// Full screen below `sm`; a centered, bounded dialog above it.
const BACKDROP_CLASS = "fixed inset-0 z-50 flex h-[100dvh] w-[100dvw] items-stretch justify-center bg-black/40 p-0 sm:items-center sm:p-4"
const PANEL_CLASS =
  "flex h-[100dvh] w-[100dvw] flex-col overflow-hidden bg-surface shadow-2xl sm:h-[min(88dvh,56rem)] sm:w-[min(94dvw,80rem)] sm:rounded-lg"
const CLOSE_CLASS = "rounded p-1.5 text-text-secondary hover:bg-surface-raised hover:text-text-primary focus:outline-none focus:ring-2 focus:ring-brand"

// Trusted popup shell for an HTML file linked from chat. Everything in the
// header (title, raw-source link, close) and the toolbar below it is rendered
// by Syrus outside the isolated frame. Unmounting it -- close button, Escape,
// backdrop -- ends the preview session (pending capability requests are
// cancelled and session-only grants expire).
export function ChatHtmlLinkModal({ link, payload, onClose }: { link: ChatHtmlLink; payload: ChatPayload; onClose: () => void }) {
  const { t } = useT("chat")
  const [revision, setRevision] = useState<string | null>(null)
  const onRevision = useCallback((value: string | null) => setRevision(value), [])
  const title = link.path

  const rawBase = payload.paths.app_source_file_raw_path
  const openPath = payload.paths.app_coding_html_preview_path

  const panelQuery = useQuery({
    queryKey: ["chat_html_link_panel", link.kind === "panel" ? link.panelId : null],
    queryFn: () => fetchPreviewPanelHistory((link as Extract<ChatHtmlLink, { kind: "panel" }>).panelId),
    enabled: link.kind === "panel" && !payload.chat.read_only,
    staleTime: 0,
    gcTime: 0,
    retry: false
  })

  let rawHref: string | null = null
  let body
  if (link.kind === "repository") {
    if (rawBase) {
      rawHref = sourceFileUrl(rawBase, link.path)
      if (revision) rawHref += `&${new URLSearchParams({ ref: revision })}`
    }
    body = openPath ? (
      <RepositoryHtmlPreview endSessionOnUnmount filePath={link.path} gitRef={null} onRevision={onRevision} openPath={openPath} />
    ) : (
      <PanelMessage>{t("html_link_unavailable")}</PanelMessage>
    )
  } else if (payload.chat.read_only) {
    // Opening a panel mints a bearer token, which only chat participants may do.
    body = <PanelMessage>{t("html_link_read_only")}</PanelMessage>
  } else if (panelQuery.isPending) {
    body = <PanelMessage>{t("html_preview_loading")}</PanelMessage>
  } else if (panelQuery.isError || !panelQuery.data) {
    body = <PanelMessage tone="error">{errorText(panelQuery.error, t)}</PanelMessage>
  } else {
    const panel = panelQuery.data
    const versionId = link.versionId ?? panel.current_version_id
    const version = panel.versions?.find((candidate) => candidate.id === versionId)
    if (!versionId || (panel.versions && !version)) {
      body = <PanelMessage tone="error">{t("html_link_version_missing")}</PanelMessage>
    } else {
      rawHref = chatPreviewPanelFileUrl(panel.app_file_base_path, link.path, versionId, true)
      body = (
        <HtmlPreviewFrame
          defaultMode={supportsBrokeredNavigation() ? (panel.execution_mode ?? "interactive") : "static"}
          endSessionOnUnmount
          entryPath={link.path}
          frameTitle={t("html_preview_frame_title", { path: panel.title })}
          modeSource="default"
          onReload={() => panelQuery.refetch()}
          panel={panel}
          revision={`v${versionId}`}
          versionId={versionId}
        />
      )
    }
  }

  return (
    <Modal
      backdropClassName={BACKDROP_CLASS}
      className={PANEL_CLASS}
      label={t("html_link_dialog_label", { title })}
      onClose={onClose}
      open
    >
      <header className="flex shrink-0 items-center gap-3 border-b border-border bg-surface px-4 py-3">
        <h2 className="min-w-0 flex-1 truncate font-mono text-sm font-semibold text-text-primary" data-testid="chat-html-link-title">
          {title}
        </h2>
        {rawHref ? (
          <a className={buttonClasses("secondary", "sm")} data-testid="chat-html-link-raw" href={rawHref} rel="noreferrer" target="_blank">
            {t("html_link_open_source")}
          </a>
        ) : null}
        <button
          aria-label={t("html_link_close")}
          className={CLOSE_CLASS}
          onClick={onClose}
          type="button"
        >
          <CloseIcon className="h-4 w-4" />
        </button>
      </header>
      <div className="min-h-0 flex-1">{body}</div>
    </Modal>
  )
}
