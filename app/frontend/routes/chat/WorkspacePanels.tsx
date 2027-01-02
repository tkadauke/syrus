import { WorkspaceActions } from "./WorkspaceActions"
import { useActionContext } from "../../actions/ActionScope"
import { usePreviewSession } from "./previewSession"
import { RelativeTimestamp } from "../../components/RelativeTimestamp"
import { Button } from "../../components/Button"
import { PanelMessage } from "../../components/PanelMessage"
import { useMutation, useQuery, useQueryClient, type UseQueryResult } from "@tanstack/react-query"
import type { KeyboardEvent as ReactKeyboardEvent, MouseEvent as ReactMouseEvent, MutableRefObject } from "react"
import { Suspense, useCallback, useEffect, useMemo, useRef, useState } from "react"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { ApiError } from "../../api/client"
import { formatClock } from "../../components/WalkthroughRecorder"
import { mergeChatPayloadUpdate, updateRecentChatCache } from "../../lib/chatCache"
import {
  chatPreviewPanelFileUrl,
  closeChatPreviewPanel,
  createWhiteboardSnapshot,
  fetchChatMedia,
  fetchChatMediaArtifact,
  fetchChatPreviewPanelAccessToken,
  fetchChatPreviewPanelFile,
  fetchPreviewPanelHistory,
  fetchChatWhiteboard,
  fetchWhiteboardSnapshot,
  fetchWhiteboardSnapshots,
  patchChatWhiteboard,
  fetchCodingFileTree,
  fetchCodingCommits,
  fetchCodingFileContent,
  codingFilePreviewUrl,
  fetchCodingDiff,
  refreshCodingRelay,
  updateChatMode,
  updateChatPreviewPanelVisibility,
  type ChatMediaImage,
  type ChatMediaArtifactSummary,
  type ChatMode,
  type ChatPayload,
  type ChatPreviewPanel,
  type ChatPreviewPanelVersion,
  type ChatPreviewPanelVisibility,
  type ChatWhiteboardScene,
  type PreviewExecutionMode,
  type PreviewPanelPayload,
  type WhiteboardSnapshot
} from "../../api/chats"
import { CloseIcon } from "../../components/CloseIcon"
import { UnderlineTabs, type UnderlineTabItem } from "../../components/Tabs"
import { Select } from "../../components/Select"
import { Modal } from "../../components/Modal"
import { ProviderAvailabilityWarning } from "../../components/ProviderAvailabilityWarning"
import { providerIconSrc } from "../../lib/pluginIcon"
import { TypedArtifactPanel } from "../../components/artifacts/TypedArtifactPanel"
import { getAppConsumer } from "../../lib/actionCable"
import type { Subscription } from "@rails/actioncable"
import { useT } from "../../hooks/useT"
import { PreviewBlockedResourceNotice, PreviewCapabilityPrompt } from "./PreviewCapabilityPrompt"
import { supportsBrokeredNavigation, usePreviewBroker } from "./usePreviewBroker"
import { RepositoryHtmlPreview } from "./RepositoryHtmlPreview"
import { ChatJobStatusPanel } from "../ChatJobStatusPanel"
import { RuntimePanel } from "../RuntimePanel"
import { errorMessage } from "../../lib/errorMessage"
import { SourceCodeTable, type SourceCodeMatch } from "../../components/FilePreviewModal"
import { Markdown } from "../../lib/Markdown"
import { cloneWhiteboardScene, normalizeWhiteboardScene, withFreshElementIds } from "./whiteboardScene"
import {
  CHAT_DIFF_FILES_COLLAPSED_KEY,
  CHAT_DIFF_FILES_WIDTH_KEY,
  CHAT_FILES_TREE_COLLAPSED_KEY,
  CHAT_FILES_TREE_DEFAULT_WIDTH,
  CHAT_FILES_TREE_MAX_WIDTH,
  CHAT_FILES_TREE_REOPEN_WIDTH,
  CHAT_FILES_TREE_SNAP_CLOSED_WIDTH,
  CHAT_FILES_TREE_WIDTH_KEY,
  type ChatQueryKey,
  WHITEBOARD_MAX_ELEMENTS
} from "./constants"
import { attachMediaLibraryImage } from "./attachMediaLibraryImage"
import {
  chatDisplayTitle,
  codingFilesTabVisible,
  snapshotKindLabel,
  secondaryButton,
  errorAsError,
  formatCurrency,
  formatTokenCount,
  localDiffTabVisible,
  truncateSnapshotName,
  withRoutePrefix
} from "./utils"
import { ImageLightbox } from "./MessageCards"
import { PinIcon } from "../../components/PinIcon"
import { newestPins, useChatPins, useHasPins } from "./pins"
import type { WorkspaceTab } from "./workspaceTabs"
import type { FileTreeNode } from "./fileTree"
import { buildFileTree } from "./fileTree"
import {
  availableWorkspaceTabs,
  clampFilesTreeWidth,
  defaultWorkspaceTab,
  isPluginTab,
  isPreviewTab,
  pluginTabIdFromTab,
  previewTabId,
  storedDiffFilesCollapsed,
  storedDiffFilesWidth,
  storedFilesTreeCollapsed,
  storedFilesTreeWidth,
  workspaceTabLabel
} from "./workspaceTabs"
import { workspaceTabBadge, type TabAttentionMap } from "./workspaceTabAttention"
import { useResizableSplitter } from "./useResizableSplitter"
import { useMediaQuery } from "../dashboard/components"
import { pluginWorkspaceTabComponentFor } from "../../pluginWorkspaceTabs"
import { parseUnifiedDiff } from "../../components/diff/diffRendering"
import { UnifiedDiffTable } from "../../components/diff/ReviewableDiff"
import { ContextFindBar } from "../../components/ContextFindBar"

// Chat workspace panels extracted from Chat.tsx: the workspace tab shell
// (ChatWorkspacePanel) and its panels — local diff, media gallery, settings
// dialog, coding files. The whiteboard panel moved to plugins/whiteboard (see
// Whiteboard::WorkspaceTabs / docs/engineering/conventions/plugins/authoring.md).
// Depends only on leaf modules and shared UI imports; unused header imports pruned.

export function ChatWorkspacePanel({
  activeTab,
  attention = {},
  contextFindOpenerRef,
  showTabs = true,
  onSelectTab,
  onToggleCollapse,
  payload,
  queryKey,
  onNotice,
  onBookmarkSelect,
  onSurfaceActive
}: {
  activeTab: WorkspaceTab | null
  attention?: TabAttentionMap
  contextFindOpenerRef?: MutableRefObject<(() => boolean) | null>
  showTabs?: boolean
  onSelectTab: (tab: WorkspaceTab | null) => void
  onToggleCollapse?: () => void
  payload: ChatPayload
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
  onBookmarkSelect: (messageId: number) => void
  onSurfaceActive?: () => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const hasPins = useHasPins(payload.chat.id, queryKey[2])
  const [closedPluginTabs, setClosedPluginTabs] = useState<string[]>([])
  useEffect(() => setClosedPluginTabs([]), [payload.chat.id])
  const visiblePayload = useMemo(
    () => ({
      ...payload,
      workspace_tabs: payload.workspace_tabs.filter((tab) => !closedPluginTabs.includes(tab.id))
    }),
    [closedPluginTabs, payload]
  )
  const tabs = useMemo(() => availableWorkspaceTabs(visiblePayload, hasPins), [visiblePayload, hasPins])
  const activePreviewPanel = isPreviewTab(activeTab) ? (payload.preview_panels.find((panel) => previewTabId(panel.id) === activeTab) ?? null) : null
  const closePreviewPanel = useMutation({
    mutationFn: (path: string) => closeChatPreviewPanel(path),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
    }
  })

  useEffect(() => {
    if (activeTab !== null && !tabs.includes(activeTab)) onSelectTab(defaultWorkspaceTab(payload))
  }, [activeTab, onSelectTab, payload, tabs])
  const tabItems = tabs.flatMap((tab): UnderlineTabItem<WorkspaceTab>[] => {
    if (!isPreviewTab(tab)) {
      const tabId = isPluginTab(tab) ? pluginTabIdFromTab(tab) : null
      const pluginTab = tabId ? payload.workspace_tabs.find((candidate) => candidate.id === tabId) : null
      const label = workspaceTabLabel(tab, t, [], payload.workspace_tabs)

      return [
        {
          key: tab,
          label,
          title: label,
          badge: workspaceTabBadge(attention[tab], t),
          labelClassName: pluginTab?.closable ? "max-w-[8rem] truncate" : undefined,
          closeLabel: pluginTab?.closable ? t("aria_close_workspace_tab", { title: label }) : undefined,
          onClose: pluginTab?.closable ? () => setClosedPluginTabs((current) => (tabId && !current.includes(tabId) ? [...current, tabId] : current)) : undefined
        }
      ]
    }

    const panel = payload.preview_panels.find((candidate) => previewTabId(candidate.id) === tab)
    if (!panel) return []

    return [
      {
        key: tab,
        label: panel.title,
        title: panel.title,
        badge: workspaceTabBadge(attention[tab], t),
        labelClassName: "max-w-[8rem] truncate",
        closeLabel: t("aria_close_preview_panel", { title: panel.title }),
        disabled: closePreviewPanel.isPending,
        onClose: () => closePreviewPanel.mutate(panel.app_close_path)
      }
    ]
  })

  return (
    <aside
      aria-label={t("aria_chat_workspace")}
      className="flex h-full w-full min-h-0 min-w-0 flex-1 flex-col border-l border-gray-200 bg-white dark:border-gray-700 dark:bg-gray-900"
      onFocusCapture={onSurfaceActive}
      onPointerDownCapture={onSurfaceActive}
    >
      {!showTabs ? null : (
        <nav
          aria-label={t("aria_workspace_tabs")}
          className="workspace-header flex min-w-0 items-center border-b border-gray-200 px-3 pt-3 text-sm font-medium dark:border-gray-700"
        >
          <UnderlineTabs
            activeKey={activeTab}
            ariaLabel={t("aria_workspace_tabs")}
            as="div"
            className="flex min-w-0 flex-1 self-stretch overflow-x-auto"
            itemClassName="relative max-w-[33vw] truncate px-3 py-2 focus-visible:-outline-offset-2"
            items={tabItems}
            onSelect={onSelectTab}
          />
          {onToggleCollapse ? (
            <button
              aria-label={t("aria_close_workspace")}
              className="ml-2 shrink-0 self-center rounded p-1.5 text-gray-400 transition hover:bg-gray-100 hover:text-gray-700 dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
              onClick={onToggleCollapse}
              title={t("aria_close_panel")}
              type="button"
            >
              <svg
                aria-hidden="true"
                className="h-4 w-4"
                fill="none"
                stroke="currentColor"
                strokeLinecap="round"
                strokeLinejoin="round"
                strokeWidth="2"
                viewBox="0 0 24 24"
                xmlns="http://www.w3.org/2000/svg"
              >
                <rect height="18" rx="2" ry="2" width="18" x="3" y="3" />
                <line x1="15" x2="15" y1="3" y2="21" />
                <polyline points="18 9 15 12 18 15" />
              </svg>
            </button>
          ) : null}
        </nav>
      )}
      <div className={`min-h-0 flex-1 ${activeTab === "files" || activePreviewPanel || isPluginTab(activeTab) ? "overflow-hidden" : "overflow-y-auto p-4"}`}>
        {activePreviewPanel ? <ChatPreviewWorkspace chat={String(payload.chat.id)} onNotice={onNotice} panel={activePreviewPanel} queryKey={queryKey} /> : null}
        {activeTab === "media" ? <MediaGallery payload={payload} queryKey={queryKey} onNotice={onNotice} /> : null}
        {activeTab === "pinned" ? <PinnedPanel payload={payload} queryKey={queryKey} onSelectMessage={onBookmarkSelect} /> : null}
        {activeTab === "files" ? (
          <CodingFilesPanel contextFindOpenerRef={contextFindOpenerRef} payload={payload} readOnly={!codingFilesTabVisible(payload)} />
        ) : null}
        {activeTab === "diff" && localDiffTabVisible(payload) ? <LocalDiffPanel chatId={payload.chat.id} /> : null}
        {activeTab === "jobs" ? <ChatJobStatusPanel chatId={payload.chat.id} onSelectMessage={onBookmarkSelect} /> : null}
        {activeTab === "runtime" ? <RuntimePanel chatId={payload.chat.id} /> : null}
        {isPluginTab(activeTab) ? <PluginWorkspaceTabPanel activeTab={activeTab} payload={payload} /> : null}
      </div>
    </aside>
  )
}

function PluginWorkspaceTabPanel({ activeTab, payload }: { activeTab: WorkspaceTab; payload: ChatPayload }) {
  const { t } = useT("chat")
  const tabId = pluginTabIdFromTab(activeTab)
  const pluginTab = payload.workspace_tabs.find((candidate) => candidate.id === tabId)
  const Component = pluginWorkspaceTabComponentFor(pluginTab?.component)

  if (!pluginTab || !Component) {
    return <PanelMessage>{t("plugin_tab_unavailable")}</PanelMessage>
  }

  return (
    <Suspense fallback={<PanelMessage>{t("loading_chat")}</PanelMessage>}>
      <Component payload={payload} tab={pluginTab} />
    </Suspense>
  )
}

function ExternalLinkIcon({ className = "" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="none" stroke="currentColor" strokeWidth="2" viewBox="0 0 24 24">
      <path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" strokeLinecap="round" strokeLinejoin="round" />
      <polyline points="15 3 21 3 21 9" strokeLinecap="round" strokeLinejoin="round" />
      <line strokeLinecap="round" strokeLinejoin="round" x1="10" x2="21" y1="14" y2="3" />
    </svg>
  )
}

function DownloadIcon({ className = "" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="none" stroke="currentColor" strokeWidth="2" viewBox="0 0 24 24">
      <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" strokeLinecap="round" strokeLinejoin="round" />
      <polyline points="7 10 12 15 17 10" strokeLinecap="round" strokeLinejoin="round" />
      <line strokeLinecap="round" strokeLinejoin="round" x1="12" x2="12" y1="15" y2="3" />
    </svg>
  )
}

function LockIcon({ className = "" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="none" stroke="currentColor" strokeWidth="2" viewBox="0 0 24 24">
      <rect height="10" rx="2" ry="2" width="16" x="4" y="11" />
      <path d="M7 11V7a5 5 0 0 1 10 0v4" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  )
}

function GlobeIcon({ className = "" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="none" stroke="currentColor" strokeWidth="2" viewBox="0 0 24 24">
      <circle cx="12" cy="12" r="9" />
      <line x1="3" x2="21" y1="12" y2="12" />
      <path d="M12 3a14.5 14.5 0 0 1 3.5 9 14.5 14.5 0 0 1-3.5 9 14.5 14.5 0 0 1-3.5-9A14.5 14.5 0 0 1 12 3z" />
    </svg>
  )
}

function previewVersionUrl(
  panel: PreviewPanelPayload,
  versionId: number | null,
  accessToken: string | null,
  mode: PreviewExecutionMode = "interactive",
  sessionUrl: string | null = null
) {
  const baseUrl = sessionUrl ?? panel.url
  if (!versionId && !accessToken && mode === "interactive") return baseUrl

  const url = new URL(baseUrl)
  if (mode !== "interactive") url.searchParams.set("mode", mode)
  if (versionId) url.searchParams.set("v", String(versionId))
  if (accessToken) url.searchParams.set("token", accessToken)
  return url.toString()
}

function previewExportUrl(panel: PreviewPanelPayload, versionId: number | null) {
  if (!versionId) return panel.app_export_path

  return `${panel.app_export_path}?${new URLSearchParams({ v: String(versionId) }).toString()}`
}

function selectedPreviewVersion(panel: PreviewPanelPayload, selectedVersionId: number | null): ChatPreviewPanelVersion | null {
  return panel.versions.find((version) => version.id === (selectedVersionId ?? panel.current_version_id)) ?? null
}

// Toolbar dropdown pattern (button + absolutely positioned listbox), same
// shape as ChatModeSelector/ChatModelSelector/ChatEffortSelector in
// Compose.tsx, opening downward since this toolbar sits above its panel
// rather than below a composer.
function PreviewVersionSelector({
  panel,
  selectedVersionId,
  onChange
}: {
  panel: PreviewPanelPayload
  selectedVersionId: number | null
  onChange: (versionId: number) => void
}) {
  const { t } = useT("chat")
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)

  useEffect(() => {
    if (!dropdownOpen) return
    function handlePointerDown(event: PointerEvent) {
      const target = event.target as Node | null
      if (!target) return
      if (dropdownRef.current?.contains(target)) return
      if (buttonRef.current?.contains(target)) return
      setDropdownOpen(false)
    }
    document.addEventListener("pointerdown", handlePointerDown)
    return () => document.removeEventListener("pointerdown", handlePointerDown)
  }, [dropdownOpen])

  if (panel.versions.length <= 1) return null

  const latestVersionId = panel.versions[0]?.id
  const currentLabel =
    selectedVersionId === latestVersionId
      ? t("preview_version_latest")
      : t("preview_version_label", { index: panel.versions.findIndex((v) => v.id === selectedVersionId) + 1 })

  return (
    <div className="relative">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("preview_version_selector_label")}
        className="!gap-1"
        onClick={() => setDropdownOpen((open) => !open)}
        ref={buttonRef}
        size="sm"
        variant="secondary"
      >
        <span className="min-w-0 truncate">{currentLabel}</span>
        <svg
          aria-hidden="true"
          className="h-3 w-3 shrink-0"
          fill="none"
          stroke="currentColor"
          strokeLinecap="round"
          strokeLinejoin="round"
          strokeWidth="2"
          viewBox="0 0 24 24"
          xmlns="http://www.w3.org/2000/svg"
        >
          <path d="M6 9l6 6 6-6" />
        </svg>
      </Button>
      {dropdownOpen ? (
        <div
          className="absolute left-0 top-full z-20 mt-1 min-w-[10rem] overflow-hidden rounded border border-gray-200 bg-white shadow-lg dark:border-gray-700 dark:bg-gray-950"
          ref={dropdownRef}
          role="listbox"
        >
          {panel.versions.map((version, index) => (
            <button
              aria-selected={selectedVersionId === version.id}
              className={`flex w-full items-center justify-between gap-2 px-3 py-2 text-left text-sm ${
                selectedVersionId === version.id
                  ? "bg-brand/10 font-medium text-brand"
                  : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
              }`}
              key={version.id}
              onClick={() => {
                onChange(version.id)
                setDropdownOpen(false)
              }}
              role="option"
              type="button"
            >
              <span>{index === 0 ? t("preview_version_latest") : t("preview_version_label", { index: index + 1 })}</span>
              <RelativeTimestamp className="text-xs text-gray-400 dark:text-gray-500" value={version.created_at} />
            </button>
          ))}
        </div>
      ) : null}
    </div>
  )
}

// Toolbar dropdown pattern, same as PreviewVersionSelector — the "share"
// control occupies the second toolbar position (after the version
// selector), toggling PreviewPanel#visibility and, once public, surfacing a
// copyable link that needs no access token to view.
function PreviewShareControl({
  panel,
  queryKey,
  onNotice,
  onVisibilityChange,
  onVisibilityUpdated
}: {
  panel: PreviewPanelPayload
  queryKey: readonly unknown[]
  onNotice: (message: string | null) => void
  onVisibilityChange?: (visibility: ChatPreviewPanelVisibility) => Promise<unknown>
  onVisibilityUpdated?: (updated: unknown) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)
  const isPublic = panel.visibility === "public"

  useEffect(() => {
    if (!dropdownOpen) return
    function handlePointerDown(event: PointerEvent) {
      const target = event.target as Node | null
      if (!target) return
      if (dropdownRef.current?.contains(target)) return
      if (buttonRef.current?.contains(target)) return
      setDropdownOpen(false)
    }
    document.addEventListener("pointerdown", handlePointerDown)
    return () => document.removeEventListener("pointerdown", handlePointerDown)
  }, [dropdownOpen])

  const updateVisibility = useMutation({
    mutationFn: (visibility: ChatPreviewPanelVisibility) =>
      onVisibilityChange ? onVisibilityChange(visibility) : updateChatPreviewPanelVisibility(panel.app_visibility_path, visibility),
    onSuccess: (updated) => {
      if (onVisibilityUpdated) {
        onVisibilityUpdated(updated)
      } else {
        mergeChatPayloadUpdate(queryClient, queryKey, updated as ChatPayload)
      }
    }
  })

  async function copyLink() {
    try {
      await navigator.clipboard.writeText(panel.url)
      onNotice(t("preview_share_link_copied"))
    } catch {
      onNotice(t("preview_share_link_copy_error"))
    }
  }

  return (
    <div className="relative">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("preview_share_selector_label", { title: panel.title })}
        className="!gap-1"
        onClick={() => setDropdownOpen((open) => !open)}
        ref={buttonRef}
        size="sm"
        variant="secondary"
      >
        {isPublic ? <GlobeIcon className="h-3 w-3" /> : <LockIcon className="h-3 w-3" />}
        <span>{isPublic ? t("preview_share_option_public") : t("preview_share_option_private")}</span>
        <svg
          aria-hidden="true"
          className="h-3 w-3 shrink-0"
          fill="none"
          stroke="currentColor"
          strokeLinecap="round"
          strokeLinejoin="round"
          strokeWidth="2"
          viewBox="0 0 24 24"
          xmlns="http://www.w3.org/2000/svg"
        >
          <path d="M6 9l6 6 6-6" />
        </svg>
      </Button>
      {dropdownOpen ? (
        <div
          className="absolute left-0 top-full z-20 mt-1 min-w-[13rem] overflow-hidden rounded border border-gray-200 bg-white shadow-lg dark:border-gray-700 dark:bg-gray-950"
          ref={dropdownRef}
          role="listbox"
        >
          <button
            aria-selected={!isPublic}
            className={`flex w-full items-center gap-2 px-3 py-2 text-left text-sm ${!isPublic ? "bg-brand font-medium text-on-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"}`}
            onClick={() => {
              updateVisibility.mutate("private")
              setDropdownOpen(false)
            }}
            role="option"
            type="button"
          >
            <LockIcon className="h-3.5 w-3.5 shrink-0" />
            <span className="flex flex-col items-start">
              <span>{t("preview_share_option_private")}</span>
              <span className={`text-xs font-normal ${!isPublic ? "text-on-brand/80" : "text-gray-400 dark:text-gray-500"}`}>
                {t("preview_share_option_private_hint")}
              </span>
            </span>
          </button>
          <button
            aria-selected={isPublic}
            className={`flex w-full items-center gap-2 px-3 py-2 text-left text-sm ${isPublic ? "bg-brand font-medium text-on-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"}`}
            onClick={() => {
              updateVisibility.mutate("public")
              setDropdownOpen(false)
            }}
            role="option"
            type="button"
          >
            <GlobeIcon className="h-3.5 w-3.5 shrink-0" />
            <span className="flex flex-col items-start">
              <span>{t("preview_share_option_public")}</span>
              <span className={`text-xs font-normal ${isPublic ? "text-on-brand/80" : "text-gray-400 dark:text-gray-500"}`}>
                {t("preview_share_option_public_hint")}
              </span>
            </span>
          </button>
          {isPublic ? (
            <Button
              className="w-full justify-start border-t border-gray-100 dark:border-gray-800"
              onClick={() => {
                void copyLink()
                setDropdownOpen(false)
              }}
              variant="secondary"
            >
              {t("preview_share_copy_link")}
            </Button>
          ) : null}
        </div>
      ) : null}
      {updateVisibility.isError ? (
        <p className="absolute left-0 top-full mt-1 whitespace-nowrap text-xs text-red-600 dark:text-red-400">
          {errorMessage(updateVisibility.error, t("preview_share_update_error"))}
        </p>
      ) : null}
    </div>
  )
}

// Private panels (the default) need a signed PreviewPanel::AccessToken
// before the iframe can resolve at all — the panel subdomain never reaches
// the main app's session-based auth, so this is the only thing that proves
// "I can already open this chat" across that origin boundary. Fetched once
// per mount/panel id; no silent background refresh (see preview_panels.md) —
// on expiry the panel just stops resolving until the chat is reloaded.
function usePreviewPanelAccessToken(
  panel: PreviewPanelPayload,
  versionId: number | null,
  mode: PreviewExecutionMode,
  enabled = true,
  viewerId: string | null = null,
  reloadNonce = 0
) {
  return useQuery({
    // reloadNonce: a granted device or asset origin changes what the frame may
    // do, which only a freshly minted token (and so a new origin) can express.
    queryKey: ["preview_panel_access_token", panel.id, versionId, mode, viewerId, reloadNonce],
    queryFn: () => fetchChatPreviewPanelAccessToken(panel.app_token_path, versionId, mode, viewerId),
    enabled,
    staleTime: Infinity,
    retry: false
  })
}

function newViewerId() {
  const bytes = new Uint8Array(8)
  crypto.getRandomValues(bytes)
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("")
}

function usePreviewHistory(panel: PreviewPanelPayload) {
  return useQuery({
    queryKey: ["preview_panel_versions", panel.id, panel.current_version_id],
    queryFn: async () => (await fetchPreviewPanelHistory(panel.id)) ?? panel,
    staleTime: Infinity
  })
}

type ChatPreviewProps = {
  chat: string
  panel: ChatPreviewPanel
  queryKey: readonly unknown[]
  onNotice: (message: string | null) => void
}

export function ChatPreviewWorkspace(props: ChatPreviewProps) {
  const { panel } = props
  const context = useActionContext()
  const search = new URLSearchParams(useLocation().search)
  const linked = search.get("workspace") === previewTabId(panel.id) ? search.get("version") : null
  const { t } = useT("chat")
  if (panel.action_owner && context && !context.snapshot().plugins.includes(panel.action_owner)) {
    return <PanelMessage>{t("plugin_tab_unavailable")}</PanelMessage>
  }
  return <VersionedPreview key={JSON.stringify([panel.id, linked])} {...props} linked={linked} />
}

function VersionedPreview({ chat, panel, queryKey, onNotice, linked }: ChatPreviewProps & { linked: string | null }) {
  const { t } = useT("chat")
  const client = useQueryClient()
  const location = useLocation()
  const navigate = useNavigate()
  const [chosen, setChosen] = useState<number | null>(() => (linked === null ? null : /^[1-9]\d*$/.test(linked) ? Number(linked) : NaN))
  const [comparison, setComparison] = useState<number | null>(null)
  const [mobile, setMobile] = useState(false)
  const version = chosen ?? panel.current_version_id
  const history = usePreviewHistory(panel)
  const versions = history.data?.versions ?? panel.versions
  const valid = versions.some((item) => item.id === version)
  function select(next: number) {
    setChosen(next)
    setComparison(null)
    // A linked preview can unmount when switching tabs. Keep the link in
    // sync so returning to this panel preserves the user's explicit choice.
    if (linked !== null && String(next) !== linked) {
      const search = new URLSearchParams(location.search)
      search.set("version", String(next))
      navigate({ search: search.toString(), hash: location.hash }, { replace: true })
    }
  }
  usePreviewSession(
    valid && version && panel.action_revision
      ? {
          chat,
          panel: panel.id,
          version,
          history: history.status,
          versions: versions.map((v) => v.id),
          revision: [version, panel.current_version_id, panel.action_revision].join("/"),
          exportUrl: previewExportUrl(panel, version),
          select,
          compare: (other) => {
            setChosen(version)
            setComparison(other)
          },
          toggleMobile: () => setMobile((value) => !value),
          refresh: () => client.invalidateQueries({ queryKey })
        }
      : null
  )
  if (chosen !== null && !valid) return <PanelMessage>{t(history.isPending ? "preview_access_pending" : "preview_access_denied")}</PanelMessage>
  return (
    <div className="flex h-full min-h-0 flex-col gap-2 overflow-auto lg:flex-row">
      <div className="mx-auto min-h-64 w-full min-w-0 flex-1 lg:min-h-0" style={mobile ? { maxWidth: 390 } : undefined}>
        <PreviewPanelFrame
          panel={panel}
          queryKey={queryKey}
          onNotice={onNotice}
          version={version}
          onVersionChange={select}
          actions={
            panel.action_owner && panel.action_revision && valid ? (
              <WorkspaceActions provider={panel.action_owner + ".preview"} target={panel.title + " · v" + version} />
            ) : null
          }
        />
      </div>
      {comparison !== null && (
        <section className="flex min-h-64 min-w-0 flex-1 flex-col border-l border-border lg:min-h-0">
          <div className="flex items-center justify-between px-2 text-sm">
            <span>
              v{version} ↔ v{comparison}
            </span>
            <Button size="sm" variant="secondary" onClick={() => setComparison(null)}>
              {t("aria_close_panel")}
            </Button>
          </div>
          <div className="min-h-0 flex-1">
            {versions.some((v) => v.id === comparison) ? (
              <PreviewPanelFrame key={comparison} panel={panel} queryKey={queryKey} onNotice={onNotice} version={comparison} />
            ) : (
              <PanelMessage tone="error">{t("preview_access_denied")}</PanelMessage>
            )}
          </div>
        </section>
      )}
    </div>
  )
}

// Origin isolation (the panel's own preview-panel-<id> subdomain, enforced by
// PreviewProxyMiddleware) is the real security boundary; sandbox is
// defense-in-depth on top of it. Never add allow-same-origin — combined with
// allow-scripts that would let framed content reach for the parent origin.
export function PreviewPanelFrame({
  actions,
  version,
  onVersionChange,
  panel,
  queryKey,
  onNotice,
  onVisibilityChange,
  onVisibilityUpdated
}: {
  actions?: React.ReactNode
  version?: number | null
  onVersionChange?: (version: number) => void
  panel: PreviewPanelPayload
  queryKey: readonly unknown[]
  onNotice: (message: string | null) => void
  onVisibilityChange?: (visibility: ChatPreviewPanelVisibility) => Promise<unknown>
  onVisibilityUpdated?: (updated: unknown) => void
}) {
  const { t } = useT("chat")
  const [localVersion, setSelectedVersionId] = useState(panel.current_version_id)
  const selectedVersionId = version === undefined ? localVersion : version
  const lastCurrentVersionId = useRef(panel.current_version_id)
  const historyQuery = usePreviewHistory(panel)
  const panelWithHistory = historyQuery.data?.versions ? historyQuery.data : panel

  useEffect(() => {
    if (panel.current_version_id !== lastCurrentVersionId.current) {
      lastCurrentVersionId.current = panel.current_version_id
      setSelectedVersionId(panel.current_version_id)
    }
  }, [panel.current_version_id])

  const selectedVersion = selectedPreviewVersion(panelWithHistory, selectedVersionId)
  const entryPath = selectedVersion?.entry_path ?? panel.entry_path
  const viewerKind = selectedVersion?.entry_viewer_kind ?? panel.entry_viewer_kind
  const rawEntryUrl = chatPreviewPanelFileUrl(panel.app_file_base_path, entryPath, selectedVersionId, true)
  const htmlViewer = viewerKind === "html"
  const [executionMode, setExecutionMode] = useState<PreviewExecutionMode>(supportsBrokeredNavigation() ? (panel.execution_mode ?? "interactive") : "static")
  // Identifies this mounted frame to the server so a "for this preview session"
  // grant outlives the reloads (and fresh origins) it causes.
  const [viewerId] = useState(newViewerId)
  const [reloadNonce, setReloadNonce] = useState(0)
  const frameRef = useRef<HTMLIFrameElement | null>(null)
  const accessToken = usePreviewPanelAccessToken(panel, selectedVersionId, executionMode, htmlViewer, viewerId, reloadNonce)
  const token = accessToken.data?.token ?? null
  const broker = usePreviewBroker({
    enabled: htmlViewer && executionMode === "interactive",
    token,
    frameRef,
    reloadFrame: () => setReloadNonce((nonce) => nonce + 1)
  })
  const canRenderPreview = !htmlViewer || !!token

  const iframeSandbox = panel.execution_modes?.[executionMode] ?? (executionMode === "static" ? "" : "allow-scripts")
  const versionedUrl = previewVersionUrl(panel, selectedVersionId, token, executionMode, accessToken.data?.url ?? null)
  const exportUrl = previewExportUrl(panel, selectedVersionId)
  const openUrl = htmlViewer ? versionedUrl : rawEntryUrl

  return (
    <div className="flex h-full min-h-0 flex-col">
      <div className="flex flex-wrap items-center gap-2 border-b border-gray-200 px-2 py-1.5 dark:border-gray-700">
        {version === undefined || onVersionChange ? (
          <PreviewVersionSelector onChange={onVersionChange ?? setSelectedVersionId} panel={panelWithHistory} selectedVersionId={selectedVersionId} />
        ) : null}
        {actions}
        <PreviewShareControl
          onNotice={onNotice}
          onVisibilityChange={onVisibilityChange}
          onVisibilityUpdated={onVisibilityUpdated}
          panel={panel}
          queryKey={queryKey}
        />
        {htmlViewer ? <PreviewModeControl interactiveAvailable={supportsBrokeredNavigation()} mode={executionMode} onChange={setExecutionMode} /> : null}
        <div className="ml-auto flex items-center gap-1">
          <a
            aria-label={t("preview_export_aria", { title: panel.title })}
            className="rounded p-1 text-gray-400 hover:bg-gray-100 hover:text-gray-700 dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
            href={exportUrl}
            title={t("preview_export")}
          >
            <DownloadIcon className="h-3.5 w-3.5" />
          </a>
          {canRenderPreview ? (
            <a
              aria-label={t("preview_open_new_tab_aria", { title: panel.title })}
              className="rounded p-1 text-gray-400 hover:bg-gray-100 hover:text-gray-700 dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
              href={openUrl}
              rel="noopener noreferrer"
              target="_blank"
              title={t("preview_open_new_tab")}
            >
              <ExternalLinkIcon className="h-3.5 w-3.5" />
            </a>
          ) : (
            <span
              aria-disabled="true"
              aria-label={t("preview_open_new_tab_aria", { title: panel.title })}
              className="rounded p-1 text-gray-300 dark:text-gray-700"
              title={t("preview_access_pending")}
            >
              <ExternalLinkIcon className="h-3.5 w-3.5" />
            </span>
          )}
        </div>
      </div>
      {broker.broker && broker.state.prompt ? (
        <PreviewCapabilityPrompt broker={broker.broker} prompt={broker.state.prompt} queued={broker.state.queued} />
      ) : null}
      {broker.broker
        ? broker.state.notices.map((notice) => <PreviewBlockedResourceNotice broker={broker.broker!} key={notice.origin} notice={notice} />)
        : null}
      {canRenderPreview ? (
        htmlViewer ? (
          <iframe
            allow={accessToken.data?.allow || undefined}
            className="h-full w-full min-h-0 flex-1 border-0"
            key={versionedUrl}
            ref={frameRef}
            referrerPolicy="no-referrer"
            sandbox={iframeSandbox}
            src={versionedUrl}
            title={panel.title}
          />
        ) : (
          <PreviewPanelNativeViewer
            entryPath={entryPath}
            panel={panel}
            rawEntryUrl={rawEntryUrl}
            selectedVersionId={selectedVersionId}
            viewerKind={viewerKind}
          />
        )
      ) : accessToken.isError ? (
        <PanelMessage tone="error">{t("preview_access_denied")}</PanelMessage>
      ) : (
        <PanelMessage>{t("preview_access_pending")}</PanelMessage>
      )}
    </div>
  )
}

// Trusted control, rendered by the app outside the framed document: the
// previewed page can neither see nor click it, so it cannot escalate its own
// execution mode. Switching reloads the frame with the matching server policy.
function PreviewModeControl({
  mode,
  onChange,
  interactiveAvailable
}: {
  mode: PreviewExecutionMode
  onChange: (mode: PreviewExecutionMode) => void
  interactiveAvailable: boolean
}) {
  const { t } = useT("chat")
  const next: PreviewExecutionMode = mode === "interactive" ? "static" : "interactive"
  return (
    <Button
      aria-label={t("preview_mode_label")}
      disabled={!interactiveAvailable && next === "interactive"}
      onClick={() => onChange(next)}
      size="sm"
      title={
        !interactiveAvailable && next === "interactive"
          ? t("preview_mode_unsupported")
          : t(mode === "interactive" ? "preview_mode_hint_interactive" : "preview_mode_hint_static")
      }
      variant="secondary"
    >
      {t(mode === "interactive" ? "preview_mode_interactive" : "preview_mode_static")}
    </Button>
  )
}

function PreviewPanelNativeViewer({
  panel,
  selectedVersionId,
  entryPath,
  viewerKind,
  rawEntryUrl
}: {
  panel: PreviewPanelPayload
  selectedVersionId: number | null
  entryPath: string
  viewerKind: string
  rawEntryUrl: string
}) {
  const { t } = useT("chat")
  const textQuery = useQuery({
    queryKey: ["preview_panel_file", panel.id, selectedVersionId, entryPath],
    queryFn: () => fetchChatPreviewPanelFile(panel.app_file_base_path, entryPath, selectedVersionId),
    enabled: viewerKind === "markdown" || viewerKind === "unsupported",
    staleTime: Infinity,
    retry: false
  })

  if (viewerKind === "markdown") {
    return <MarkdownPreviewPanel entryPath={entryPath} query={textQuery} rawEntryUrl={rawEntryUrl} />
  }

  if (viewerKind === "pdf") {
    return <iframe className="h-full w-full min-h-0 flex-1 border-0 bg-white dark:bg-gray-950" src={rawEntryUrl} title={entryPath} />
  }

  if (viewerKind === "image") {
    return <ImagePreviewPanel entryPath={entryPath} rawEntryUrl={rawEntryUrl} />
  }

  return (
    <div className="flex h-full min-h-0 flex-col overflow-hidden">
      <div className="border-b border-gray-200 px-3 py-2 font-mono text-xs text-gray-600 dark:border-gray-700 dark:text-gray-300">{entryPath}</div>
      <div className="min-h-0 flex-1 overflow-auto">
        {textQuery.isPending ? (
          <PanelMessage>{t("preview_source_loading")}</PanelMessage>
        ) : textQuery.isError ? (
          <PanelMessage tone="error">{errorMessage(textQuery.error, t("preview_source_error"))}</PanelMessage>
        ) : textQuery.data?.binary ? (
          <PanelMessage>{t("preview_unsupported_binary")}</PanelMessage>
        ) : (
          <SourceCodeTable content={textQuery.data?.content ?? ""} path={entryPath} targetLine={null} testId="coding-source-viewer" />
        )}
      </div>
      <div className="flex shrink-0 items-center justify-end gap-2 border-t border-gray-200 px-3 py-2 dark:border-gray-700">
        <a className={secondaryButton()} href={rawEntryUrl} rel="noopener noreferrer" target="_blank">
          {t("preview_open_raw")}
        </a>
      </div>
    </div>
  )
}

function MarkdownPreviewPanel({
  entryPath,
  query,
  rawEntryUrl
}: {
  entryPath: string
  query: UseQueryResult<Awaited<ReturnType<typeof fetchChatPreviewPanelFile>>>
  rawEntryUrl: string
}) {
  const { t } = useT("chat")
  const [mode, setMode] = useState<"preview" | "source">("preview")

  return (
    <div className="flex h-full min-h-0 flex-col overflow-hidden">
      <div className="flex shrink-0 items-center gap-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <span className="min-w-0 flex-1 truncate font-mono text-xs text-gray-600 dark:text-gray-300">{entryPath}</span>
        <div className="flex rounded border border-gray-200 p-0.5 text-xs dark:border-gray-700">
          <button
            className={`rounded px-2 py-1 ${mode === "preview" ? "bg-gray-900 text-white dark:bg-gray-100 dark:text-gray-900" : "text-gray-600 dark:text-gray-300"}`}
            onClick={() => setMode("preview")}
            type="button"
          >
            {t("preview_mode_preview")}
          </button>
          <button
            className={`rounded px-2 py-1 ${mode === "source" ? "bg-gray-900 text-white dark:bg-gray-100 dark:text-gray-900" : "text-gray-600 dark:text-gray-300"}`}
            onClick={() => setMode("source")}
            type="button"
          >
            {t("preview_mode_source")}
          </button>
        </div>
        <a className={secondaryButton()} href={rawEntryUrl} rel="noopener noreferrer" target="_blank">
          {t("preview_open_raw")}
        </a>
      </div>
      <div className="min-h-0 flex-1 overflow-auto">
        {query.isPending ? (
          <PanelMessage>{t("preview_source_loading")}</PanelMessage>
        ) : query.isError ? (
          <PanelMessage tone="error">{errorMessage(query.error, t("preview_source_error"))}</PanelMessage>
        ) : mode === "preview" ? (
          <div className="mx-auto max-w-4xl px-5 py-4">
            <Markdown className="chat-prose text-gray-800 dark:text-gray-100" text={query.data?.content ?? ""} />
          </div>
        ) : (
          <SourceCodeTable content={query.data?.content ?? ""} path={entryPath} targetLine={null} testId="coding-source-viewer" />
        )}
      </div>
    </div>
  )
}

const imageBackgroundClasses = {
  checkerboard:
    "bg-[linear-gradient(45deg,#d1d5db_25%,transparent_25%),linear-gradient(-45deg,#d1d5db_25%,transparent_25%),linear-gradient(45deg,transparent_75%,#d1d5db_75%),linear-gradient(-45deg,transparent_75%,#d1d5db_75%)] bg-[length:20px_20px] bg-[position:0_0,0_10px,10px_-10px,-10px_0] bg-white dark:bg-gray-950",
  white: "bg-white",
  dark: "bg-gray-950",
  neutral: "bg-amber-50 dark:bg-amber-100"
}

function ImagePreviewPanel({ entryPath, rawEntryUrl }: { entryPath: string; rawEntryUrl: string }) {
  const { t } = useT("chat")
  const [zoom, setZoom] = useState(1)
  const [fit, setFit] = useState(true)
  const [background, setBackground] = useState<keyof typeof imageBackgroundClasses>("checkerboard")

  function zoomBy(delta: number) {
    setFit(false)
    setZoom((current) => Math.min(4, Math.max(0.25, Number((current + delta).toFixed(2)))))
  }

  return (
    <div className="flex h-full min-h-0 flex-col overflow-hidden">
      <div className="flex shrink-0 flex-wrap items-center gap-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <span className="min-w-0 flex-1 truncate font-mono text-xs text-gray-600 dark:text-gray-300">{entryPath}</span>
        <button className={secondaryButton()} onClick={() => setFit(true)} type="button">
          {t("preview_image_fit")}
        </button>
        <button aria-label={t("preview_image_zoom_out")} className={secondaryButton()} onClick={() => zoomBy(-0.25)} type="button">
          -
        </button>
        <button aria-label={t("preview_image_zoom_in")} className={secondaryButton()} onClick={() => zoomBy(0.25)} type="button">
          +
        </button>
        <button
          className={secondaryButton()}
          onClick={() => {
            setFit(false)
            setZoom(1)
          }}
          type="button"
        >
          {t("preview_image_actual")}
        </button>
        <Select
          aria-label={t("preview_image_background")}
          className="text-xs"
          fullWidth={false}
          value={background}
          onChange={(event) => setBackground(event.target.value as keyof typeof imageBackgroundClasses)}
        >
          <option value="checkerboard">{t("preview_image_background_checkerboard")}</option>
          <option value="white">{t("preview_image_background_white")}</option>
          <option value="dark">{t("preview_image_background_dark")}</option>
          <option value="neutral">{t("preview_image_background_neutral")}</option>
        </Select>
        <a className={secondaryButton()} href={rawEntryUrl} rel="noopener noreferrer" target="_blank">
          {t("preview_open_raw")}
        </a>
      </div>
      <div className={`min-h-0 flex-1 overflow-auto ${imageBackgroundClasses[background]}`}>
        <div className="flex min-h-full items-center justify-center p-4">
          <img
            alt={entryPath}
            className={fit ? "max-h-full max-w-full object-contain" : "max-w-none"}
            src={rawEntryUrl}
            style={fit ? undefined : { width: `${zoom * 100}%` }}
          />
        </div>
      </div>
    </div>
  )
}

// Every pinned message for the chat, newest first. Clicking a row reuses
// the same bookmark scroll-to-anchor handler (onBookmarkSelect) as the
// top-of-chat PinnedMessagesBar preview — navigating to a message is
// identical for bookmarks and pins.
function PinnedPanel({ payload, queryKey, onSelectMessage }: { payload: ChatPayload; queryKey: ChatQueryKey; onSelectMessage: (messageId: number) => void }) {
  const { t } = useT("chat")
  const search = queryKey[2]
  const pinsQuery = useChatPins(payload.chat.id, search)
  const pins = pinsQuery.data?.pins ?? []
  const sortedPins = newestPins(pins, pins.length)

  if (pinsQuery.isPending) return <PanelMessage>{t("pinned_panel_loading")}</PanelMessage>
  if (pinsQuery.isError) return <PanelMessage tone="error">{errorMessage(pinsQuery.error, t("pinned_panel_error"))}</PanelMessage>
  if (sortedPins.length === 0) return <PanelMessage>{t("pinned_panel_empty")}</PanelMessage>

  return (
    <ul aria-label={t("aria_pinned_messages")} className="space-y-1.5">
      {sortedPins.map((pin) => (
        <li key={pin.id}>
          <button
            className="flex w-full min-w-0 items-start gap-2 rounded border border-gray-200 bg-white p-2 text-left text-sm hover:border-brand/30 hover:bg-brand/10 dark:border-gray-700 dark:bg-gray-950"
            onClick={() => onSelectMessage(pin.chat_message_id)}
            type="button"
          >
            <PinIcon className="mt-0.5 h-3.5 w-3.5 shrink-0 text-brand" />
            <span className="min-w-0 flex-1">
              <span className="block truncate text-gray-800 dark:text-gray-100">{pin.text || t("pinned_message_empty")}</span>
              <span className="mt-0.5 flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-400">
                <span>{pin.role === "user" ? t("pinned_role_user") : t("pinned_role_assistant")}</span>
                <span aria-hidden="true">·</span>
                <RelativeTimestamp value={pin.created_at} />
              </span>
            </span>
          </button>
        </li>
      ))}
    </ul>
  )
}

type DiffMode = "head" | "staged"

type LocalDiffState = {
  diff: string | null
  mode: DiffMode
  loading: boolean
  error: string | null
}

function LocalDiffPanel({ chatId }: { chatId: number }) {
  const { t } = useT("chat")
  const [state, setState] = useState<LocalDiffState>({ diff: null, mode: "head", loading: true, error: null })
  const subscriptionRef = useRef<Subscription | null>(null)

  useEffect(() => {
    const sub = getAppConsumer().subscriptions.create(
      { channel: "LocalDiffChannel", chat_id: chatId },
      {
        connected() {
          // Initial diff requested automatically by channel on subscribe.
        },
        received(data: { type?: string; diff?: string | null; mode?: string; error?: string | null }) {
          if (data.type !== "diff_result") return
          const mode: DiffMode = data.mode === "staged" ? "staged" : "head"
          setState({ diff: data.diff ?? null, mode, loading: false, error: data.error ?? null })
        }
      }
    )
    subscriptionRef.current = sub
    return () => sub.unsubscribe()
  }, [chatId])

  function refresh(mode: DiffMode) {
    setState((s) => ({ ...s, loading: true, error: null }))
    subscriptionRef.current?.perform("receive", { mode })
  }

  const { diff, mode, loading, error } = state
  const isEmpty = !loading && !error && (diff === null || diff === "")

  return (
    <div className="flex flex-col gap-3">
      <div className="flex items-center justify-between gap-2">
        <div className="flex gap-1 rounded border border-gray-200 p-0.5 dark:border-gray-700">
          <button
            className={`rounded px-2 py-0.5 text-xs font-medium transition ${mode === "head" ? "bg-gray-900 text-white dark:bg-gray-100 dark:text-gray-900" : "text-gray-600 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100"}`}
            disabled={loading}
            onClick={() => refresh("head")}
            type="button"
          >
            HEAD
          </button>
          <button
            className={`rounded px-2 py-0.5 text-xs font-medium transition ${mode === "staged" ? "bg-gray-900 text-white dark:bg-gray-100 dark:text-gray-900" : "text-gray-600 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100"}`}
            disabled={loading}
            onClick={() => refresh("staged")}
            type="button"
          >
            {t("diff_mode_staged")}
          </button>
        </div>
        <button
          aria-label={t("aria_refresh_diff")}
          className="rounded p-1 text-gray-400 transition hover:bg-gray-100 hover:text-gray-700 disabled:cursor-not-allowed disabled:opacity-50 dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
          disabled={loading}
          onClick={() => refresh(mode)}
          title={t("aria_refresh")}
          type="button"
        >
          <svg
            aria-hidden="true"
            className={`h-4 w-4 ${loading ? "animate-spin" : ""}`}
            fill="none"
            stroke="currentColor"
            strokeLinecap="round"
            strokeLinejoin="round"
            strokeWidth="2"
            viewBox="0 0 24 24"
            xmlns="http://www.w3.org/2000/svg"
          >
            <path d="M23 4v6h-6" />
            <path d="M1 20v-6h6" />
            <path d="M3.51 9a9 9 0 0 1 14.85-3.36L23 10M1 14l4.64 4.36A9 9 0 0 0 20.49 15" />
          </svg>
        </button>
      </div>

      {loading && diff === null ? (
        <p className="text-sm text-gray-500 dark:text-gray-400">{t("diff_loading")}</p>
      ) : error ? (
        <p className="text-sm text-red-600 dark:text-red-400">
          {error === "not_connected" ? t("local_diff_daemon_not_connected") : t("local_diff_error", { code: error })}
        </p>
      ) : isEmpty ? (
        <p className="text-sm text-gray-500 dark:text-gray-400">{mode === "staged" ? t("local_diff_no_staged") : t("local_diff_no_uncommitted")}</p>
      ) : (
        <div className="overflow-x-auto rounded border border-gray-200 bg-gray-50 dark:border-gray-700 dark:bg-gray-950">
          <UnifiedDiffViewer diff={diff!} />
        </div>
      )}
    </div>
  )
}

function MediaGallery({ payload, queryKey, onNotice }: { payload: ChatPayload; queryKey: ChatQueryKey; onNotice: (message: string | null) => void }) {
  const { t } = useT("chat")
  const walkthroughs = payload.video_walkthroughs || []
  const walkthroughStateLabel = (state: string) =>
    (
      ({
        uploaded: t("walkthrough_state_uploaded"),
        analyzing: t("walkthrough_state_analyzing"),
        analyzed: t("walkthrough_state_analyzed"),
        failed: t("walkthrough_state_failed")
      }) as Record<string, string>
    )[state] || state
  const [lightboxImageIndex, setLightboxImageIndex] = useState<number | null>(null)
  const [loadingSnapshotId, setLoadingSnapshotId] = useState<number | null>(null)
  const [snapshotError, setSnapshotError] = useState<string | null>(null)
  const [selectedArtifactType, setSelectedArtifactType] = useState<string | null>(null)
  const [additionalImages, setAdditionalImages] = useState<ChatMediaImage[]>([])
  const [additionalArtifacts, setAdditionalArtifacts] = useState<ChatMediaArtifactSummary[]>([])
  const queryClient = useQueryClient()
  const snapshots = useQuery({
    queryKey: ["whiteboard_snapshots", String(payload.chat.id)],
    queryFn: () => fetchWhiteboardSnapshots(payload.chat.id),
    enabled: payload.chat.id != null
  })
  const media = useQuery({
    queryKey: ["chat_media", String(payload.chat.id)],
    queryFn: () => fetchChatMedia(payload.chat.id),
    enabled: payload.chat.id != null
  })
  const moreImages = useMutation({
    mutationFn: (offset: number) => fetchChatMedia(payload.chat.id, { chatImages: offset }),
    onSuccess: (page) => setAdditionalImages((current) => [...current, ...page.chat_images])
  })
  const moreArtifacts = useMutation({
    mutationFn: (offset: number) => fetchChatMedia(payload.chat.id, { typedArtifacts: offset }),
    onSuccess: (page) => setAdditionalArtifacts((current) => [...current, ...page.typed_artifacts])
  })
  const selectedArtifact = useQuery({
    queryKey: ["chat_media_artifact", String(payload.chat.id), selectedArtifactType],
    queryFn: () => fetchChatMediaArtifact(payload.chat.id, selectedArtifactType!),
    enabled: selectedArtifactType != null
  })
  useEffect(() => {
    setAdditionalImages([])
    setAdditionalArtifacts([])
    setSelectedArtifactType(null)
  }, [payload.chat.id])
  const chatBusy = Boolean(payload.chat.agent_busy ?? (payload as ChatPayload & { agent_busy?: boolean }).agent_busy)
  const snapshotLoading = loadingSnapshotId != null
  const snapshotItems = snapshots.data?.whiteboard_snapshots || []
  const artifactItems = [...(media.data?.typed_artifacts || []), ...additionalArtifacts]
  // Sourced from the chat's full attachment history, not payload.messages --
  // the currently loaded message window is paginated.
  const images = [...(media.data?.chat_images || []), ...additionalImages]
  const imagePagination = moreImages.data?.pagination?.chat_images || media.data?.pagination?.chat_images
  const artifactPagination = moreArtifacts.data?.pagination?.typed_artifacts || media.data?.pagination?.typed_artifacts
  const lightboxImage = lightboxImageIndex == null ? null : images[lightboxImageIndex] || null
  const previousLightboxImage = lightboxImageIndex != null && lightboxImageIndex > 0 ? images[lightboxImageIndex - 1] : null
  const nextLightboxImage = lightboxImageIndex != null && lightboxImageIndex < images.length - 1 ? images[lightboxImageIndex + 1] : null

  async function loadSnapshot(snapshot: WhiteboardSnapshot) {
    if (chatBusy || snapshotLoading) return

    setSnapshotError(null)
    setLoadingSnapshotId(snapshot.id)
    try {
      const fullSnapshot = await fetchWhiteboardSnapshot(payload.chat.id, snapshot.id)
      const snapshotScene = cloneWhiteboardScene(normalizeWhiteboardScene(fullSnapshot.scene_json))
      const current = await fetchChatWhiteboard(payload.paths.app_whiteboard_path)
      const currentScene = cloneWhiteboardScene(normalizeWhiteboardScene(current.scene_json))
      const nextElements = [...currentScene.elements, ...withFreshElementIds(snapshotScene.elements)]

      if (nextElements.length > WHITEBOARD_MAX_ELEMENTS) {
        throw new ApiError(t("snapshot_element_limit_error", { count: WHITEBOARD_MAX_ELEMENTS }), { status: 422 })
      }

      if (currentScene.elements.length > 0) {
        await createWhiteboardSnapshot(payload.chat.id, {
          scene_json: currentScene,
          snapshot_kind: "auto_before_load",
          name: t("snapshot_before_load", { date: new Date().toLocaleString() })
        })
      }

      const mergedScene: ChatWhiteboardScene = {
        elements: nextElements,
        appState: currentScene.appState,
        files: { ...currentScene.files, ...snapshotScene.files }
      }
      const result = await patchChatWhiteboard(payload.paths.app_whiteboard_path, {
        ...mergedScene,
        expected_version: current.version
      })
      if (result.status === 409) throw new ApiError(t("snapshot_whiteboard_changed"), { status: 409 })

      queryClient.setQueryData<ChatPayload>(queryKey, (currentPayload) => {
        if (!currentPayload) return currentPayload

        return {
          ...currentPayload,
          whiteboard: {
            version: result.payload.version,
            ...mergedScene,
            loaded: true
          }
        }
      })
      await queryClient.invalidateQueries({ queryKey: ["whiteboard_snapshots", String(payload.chat.id)] })
      onNotice(t("snapshot_loaded", { name: fullSnapshot.name || t("snapshot_name_default") }))
    } catch (error) {
      setSnapshotError(errorMessage(errorAsError(error), t("snapshot_load_error")))
    } finally {
      setLoadingSnapshotId(null)
    }
  }

  // Fetches the image and merges it into the target chat's attachment draft
  // directly (attachMediaLibraryImage.ts), independent of whether that chat's
  // Compose is currently mounted -- on the mobile single-pane layout the
  // Media tab and the composer are mutually exclusive (see Chat.tsx's
  // activeMobileTab branch), so a mounted-Compose-only path silently no-ops
  // there. The result is awaited so the notice reflects what actually
  // happened rather than assuming success.
  async function attachImageToComposer(image: ChatMediaImage) {
    const src = image.image_url
    if (!src) return

    const result = await attachMediaLibraryImage({
      chatId: String(payload.chat.id),
      url: src,
      name: image.title || image.filename || "image attachment",
      mimeType: image.content_type || "image/png"
    })
    onNotice(result.ok ? t("image_attached_notice") : t("media_attach_error"))
  }

  if (
    images.length === 0 &&
    snapshotItems.length === 0 &&
    walkthroughs.length === 0 &&
    artifactItems.length === 0 &&
    !snapshots.isPending &&
    !snapshots.isError &&
    !media.isPending &&
    !media.isError
  ) {
    return <PanelMessage>{t("media_empty")}</PanelMessage>
  }

  return (
    <div className="space-y-5">
      {snapshots.isPending ? <PanelMessage>{t("snapshots_loading")}</PanelMessage> : null}
      {snapshots.isError ? <PanelMessage tone="error">{errorMessage(snapshots.error, t("snapshots_load_error"))}</PanelMessage> : null}
      {snapshotError ? <PanelMessage tone="error">{snapshotError}</PanelMessage> : null}
      {media.isError ? <PanelMessage tone="error">{errorMessage(media.error, t("artifacts_load_error"))}</PanelMessage> : null}
      {chatBusy ? (
        <div className="rounded border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-100">
          {t("chat_busy")}
        </div>
      ) : null}

      {artifactItems.length > 0 ? (
        <section className="space-y-2">
          <h2 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("chat_artifacts")}</h2>
          <div className="space-y-2">
            {artifactItems.map((artifact) => {
              const selected = selectedArtifactType === artifact.type
              return (
                <article className="rounded border border-gray-200 bg-white p-3 dark:border-gray-700 dark:bg-gray-950" key={artifact.type}>
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <div className="truncate text-sm font-medium text-gray-900 dark:text-gray-100" title={artifact.title}>
                        {artifact.title}
                      </div>
                      <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-gray-500 dark:text-gray-400">
                        <span className="rounded bg-gray-100 px-1.5 py-0.5 font-medium text-gray-600 dark:bg-gray-800 dark:text-gray-300">{artifact.type}</span>
                        <span>
                          <RelativeTimestamp value={artifact.created_at} />
                        </span>
                      </div>
                    </div>
                    <button
                      className={`${secondaryButton()} shrink-0 px-2 py-1 text-xs`}
                      onClick={() => setSelectedArtifactType(selected ? null : artifact.type)}
                      type="button"
                    >
                      {selected ? t("artifact_hide") : t("artifact_view")}
                    </button>
                  </div>
                  {selected ? (
                    <div className="mt-3">
                      {selectedArtifact.isPending ? (
                        <PanelMessage>{t("common:loading")}</PanelMessage>
                      ) : selectedArtifact.isError ? (
                        <PanelMessage tone="error">{errorMessage(selectedArtifact.error, t("artifacts_load_error"))}</PanelMessage>
                      ) : selectedArtifact.data ? (
                        <TypedArtifactPanel artifacts={[selectedArtifact.data.typed_artifact]} />
                      ) : null}
                    </div>
                  ) : null}
                </article>
              )
            })}
          </div>
          {artifactPagination?.has_more && artifactPagination.next_offset != null ? (
            <Button
              className="w-full"
              disabled={moreArtifacts.isPending}
              onClick={() => moreArtifacts.mutate(artifactPagination.next_offset!)}
              variant="secondary"
            >
              {moreArtifacts.isPending ? t("common:loading") : t("media_load_more_artifacts")}
            </Button>
          ) : null}
        </section>
      ) : null}

      {snapshotItems.length > 0 ? (
        <section className="space-y-2">
          <h2 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("whiteboard_snapshots")}</h2>
          <div className="space-y-2">
            {snapshotItems.map((snapshot) => (
              <article className="rounded border border-gray-200 bg-white p-3 dark:border-gray-700 dark:bg-gray-950" key={snapshot.id}>
                <div className="flex items-start justify-between gap-3">
                  <div className="min-w-0">
                    <div className="truncate text-sm font-medium text-gray-900 dark:text-gray-100" title={snapshot.name || t("snapshot")}>
                      {truncateSnapshotName(snapshot.name || t("snapshot"))}
                    </div>
                    <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-gray-500 dark:text-gray-400">
                      <span className="rounded bg-gray-100 px-1.5 py-0.5 font-medium text-gray-600 dark:bg-gray-800 dark:text-gray-300">
                        {snapshotKindLabel(snapshot.snapshot_kind)}
                      </span>
                      <span>{t("whiteboard_element_count", { count: snapshot.element_count })}</span>
                      <span>
                        <RelativeTimestamp value={snapshot.created_at} />
                      </span>
                    </div>
                  </div>
                  <button
                    className={`${secondaryButton()} shrink-0 px-2 py-1 text-xs`}
                    disabled={chatBusy || snapshotLoading}
                    onClick={() => void loadSnapshot(snapshot)}
                    type="button"
                  >
                    {loadingSnapshotId === snapshot.id ? t("common:loading") : t("snapshot_load")}
                  </button>
                </div>
              </article>
            ))}
          </div>
        </section>
      ) : null}

      {walkthroughs.length > 0 ? (
        <section className="space-y-2">
          <h2 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("walkthrough_media_heading")}</h2>
          <div className="space-y-2">
            {walkthroughs.map((walkthrough) => (
              <article
                className="rounded border border-gray-200 bg-white p-3 dark:border-gray-700 dark:bg-gray-950"
                id={`walkthrough-${walkthrough.id}`}
                key={walkthrough.id}
              >
                <div className="flex items-start gap-3">
                  <div aria-hidden="true" className="flex h-10 w-10 shrink-0 items-center justify-center rounded bg-gray-100 text-lg dark:bg-gray-800">
                    🎥
                  </div>
                  <div className="min-w-0 flex-1">
                    <div className="truncate text-sm font-medium text-gray-900 dark:text-gray-100" title={walkthrough.title}>
                      {walkthrough.title}
                    </div>
                    <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-gray-500 dark:text-gray-400">
                      {walkthrough.duration_seconds != null ? <span className="tabular-nums">{formatClock(walkthrough.duration_seconds)}</span> : null}
                      <span className="rounded bg-gray-100 px-1.5 py-0.5 font-medium text-gray-600 dark:bg-gray-800 dark:text-gray-300">
                        {walkthroughStateLabel(walkthrough.state)}
                      </span>
                      <span>
                        <RelativeTimestamp value={walkthrough.created_at} />
                      </span>
                    </div>
                    {walkthrough.state === "failed" && walkthrough.error_message ? (
                      <p className="mt-1 text-xs text-red-600 dark:text-red-400">{walkthrough.error_message}</p>
                    ) : null}
                    {!walkthrough.has_video && walkthrough.state !== "failed" ? (
                      <p className="mt-1 text-xs text-gray-400 dark:text-gray-500">{t("walkthrough_media_expired")}</p>
                    ) : null}
                  </div>
                </div>
              </article>
            ))}
          </div>
        </section>
      ) : null}

      {images.length > 0 ? (
        <section className="space-y-2">
          <h2 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("image_attachments")}</h2>
          <div className="grid grid-cols-3 gap-2">
            {images.map((image, index) => {
              const src = image.image_url
              const name = image.title || image.filename || "image attachment"

              return (
                <figure className="group/media min-w-0 space-y-1" key={image.id}>
                  <div className="relative aspect-square overflow-hidden rounded border border-gray-200 bg-gray-50 dark:border-gray-700 dark:bg-gray-950">
                    <button
                      aria-label={t("image_open_aria", { name })}
                      className="h-full w-full p-0 focus:outline-none focus:ring-2 focus:ring-inset focus:ring-brand"
                      onClick={() => setLightboxImageIndex(index)}
                      title={name}
                      type="button"
                    >
                      <img
                        alt={name}
                        className="h-full w-full object-contain transition group-hover/media:scale-105"
                        src={image.thumbnail_url || image.image_url}
                      />
                    </button>
                    <a
                      aria-label={t("image_download_aria", { name })}
                      className="absolute right-1 top-1 rounded bg-white/90 px-2 py-1 text-xs font-medium text-gray-700 opacity-0 shadow transition hover:bg-white hover:text-gray-900 focus:opacity-100 focus:outline-none focus:ring-2 focus:ring-brand group-hover/media:opacity-100 dark:bg-gray-900/90 dark:text-gray-200 dark:hover:bg-gray-900"
                      download={image.filename || name}
                      href={src}
                    >
                      {t("image_download")}
                    </a>
                    <button
                      aria-label={t("image_attach_aria", { name })}
                      className="absolute bottom-1 right-1 rounded bg-white/90 px-2 py-1 text-xs font-medium text-gray-700 opacity-0 shadow transition hover:bg-white hover:text-gray-900 focus:opacity-100 focus:outline-none focus:ring-2 focus:ring-brand group-hover/media:opacity-100 dark:bg-gray-900/90 dark:text-gray-200 dark:hover:bg-gray-900"
                      onClick={() => void attachImageToComposer(image)}
                      type="button"
                    >
                      {t("image_attach_to_message")}
                    </button>
                  </div>
                  <figcaption className="truncate text-xs text-gray-600 dark:text-gray-300" title={name}>
                    {name}
                  </figcaption>
                </figure>
              )
            })}
          </div>
          {imagePagination?.has_more && imagePagination.next_offset != null ? (
            <Button className="w-full" disabled={moreImages.isPending} onClick={() => moreImages.mutate(imagePagination.next_offset!)} variant="secondary">
              {moreImages.isPending ? t("common:loading") : t("media_load_more_images")}
            </Button>
          ) : null}
        </section>
      ) : null}
      {lightboxImage ? (
        <ImageLightbox
          extraAction={{ label: t("image_attach_to_message"), onClick: () => void attachImageToComposer(lightboxImage) }}
          hasNext={lightboxImageIndex != null && lightboxImageIndex < images.length - 1}
          hasPrevious={lightboxImageIndex != null && lightboxImageIndex > 0}
          imageCount={images.length}
          imageIndex={lightboxImageIndex ?? 0}
          name={lightboxImage.title || lightboxImage.filename || t("image_attachment")}
          nextSrc={nextLightboxImage?.image_url || null}
          onClose={() => setLightboxImageIndex(null)}
          onNext={() => setLightboxImageIndex((index) => (index == null ? index : Math.min(index + 1, images.length - 1)))}
          onPrevious={() => setLightboxImageIndex((index) => (index == null ? index : Math.max(index - 1, 0)))}
          previousSrc={previousLightboxImage?.image_url || null}
          src={lightboxImage.image_url}
        />
      ) : null}
    </div>
  )
}

export function ChatSettingsDialog({
  payload,
  prefix,
  queryKey,
  onClose
}: {
  payload: ChatPayload
  prefix: string
  queryKey: ChatQueryKey
  onClose: () => void
}) {
  const queryClient = useQueryClient()
  const { t } = useT("chat")
  const selectedProvider = payload.chat.effective_chat_provider || payload.chat.chat_provider || ""
  const selectedProviderLabel = payload.chat.effective_chat_provider_label || selectedProvider

  const modeOptions: Array<{ value: ChatMode; label: string }> = [
    { value: "planning", label: t("mode_planning") },
    ...(payload.coding_mode_enabled ? [{ value: "coding" as ChatMode, label: t("mode_coding") }] : []),
    ...(payload.local_mode_enabled ? [{ value: "local" as ChatMode, label: t("mode_local") }] : [])
  ]
  const mode = useMutation({
    mutationFn: (value: string) => updateChatMode(payload.chat.id, (value as ChatMode) || null),
    onSuccess: (updated) => {
      const chatPayload = mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, chatPayload.chat)
    }
  })

  return (
    <Modal
      backdropClassName="fixed inset-0 z-40 flex items-center justify-center bg-gray-950/35 p-4"
      className="w-full max-w-md rounded border border-gray-200 bg-white p-4 shadow-lg dark:border-gray-700 dark:bg-gray-900"
      labelledBy="chat-settings-title"
      onClose={onClose}
      open
    >
      <div className="mb-4 flex items-start justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold text-gray-900 dark:text-gray-100" id="chat-settings-title">
            {t("chat_settings")}
          </h2>
          <p className="mt-1 break-words text-sm text-gray-600 dark:text-gray-300">{chatDisplayTitle(payload.chat)}</p>
        </div>
        <button
          aria-label={t("aria_close_settings")}
          className="rounded p-1 text-gray-500 hover:bg-gray-100 hover:text-gray-700 dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-200"
          onClick={onClose}
          type="button"
        >
          <CloseIcon className="h-4 w-4" />
        </button>
      </div>
      <div className="space-y-3 text-sm">
        <div>
          <span className="mb-1 block text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("provider")}</span>
          <span className="flex items-center gap-1 text-sm text-gray-700 dark:text-gray-200">
            {selectedProvider ? <img alt="" aria-hidden="true" className="h-4 w-4 shrink-0" src={providerIconSrc(selectedProvider)} /> : null}
            <span>{selectedProviderLabel}</span>
            <ProviderAvailabilityWarning availability={payload.chat.provider_availability} />
          </span>
        </div>
        <label className="block">
          <span className="mb-1 block text-xs font-medium uppercase text-gray-500 dark:text-gray-400">{t("mode_label")}</span>
          <div className="flex rounded border border-gray-300 bg-white dark:border-gray-700 dark:bg-gray-950" role="group" aria-label={t("mode_label")}>
            {modeOptions.map(({ value, label }) => (
              <button
                className={[
                  "flex-1 px-3 py-2 text-sm first:rounded-l last:rounded-r focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-brand",
                  (payload.chat.mode || "planning") === value
                    ? "bg-brand font-medium text-on-brand"
                    : "text-gray-700 hover:bg-gray-50 dark:text-gray-200 dark:hover:bg-gray-800",
                  mode.isPending ? "cursor-not-allowed opacity-50" : ""
                ].join(" ")}
                disabled={mode.isPending}
                key={value}
                onClick={() => mode.mutate(value)}
                type="button"
              >
                {label}
              </button>
            ))}
          </div>
          <span className="mt-1 block text-xs text-gray-500 dark:text-gray-400">{t("mode_hint")}</span>
        </label>
        {mode.isError ? <div className="text-xs text-red-700 dark:text-red-300">{errorMessage(mode.error, t("mode_update_error"))}</div> : null}
        {payload.chat.repository?.repository_path ? (
          <Link
            className="block rounded border border-gray-200 px-3 py-2 text-gray-700 hover:border-brand/30 hover:bg-brand/10 hover:text-brand dark:border-gray-700 dark:text-gray-200"
            onClick={onClose}
            to={withRoutePrefix(`${payload.chat.repository.repository_path}/edit`, prefix)}
          >
            {t("chat_settings_repo")}
          </Link>
        ) : null}
        <Link
          className="block rounded border border-gray-200 px-3 py-2 text-gray-700 hover:border-brand/30 hover:bg-brand/10 hover:text-brand dark:border-gray-700 dark:text-gray-200"
          onClick={onClose}
          to={withRoutePrefix("/credentials", prefix)}
        >
          {t("chat_settings_credentials")}
        </Link>
      </div>
    </Modal>
  )
}

export function UsageOverlay({ payload }: { payload: ChatPayload }) {
  return (
    <p className="pointer-events-none absolute left-0 right-0 top-0 border-b border-gray-100 bg-white/95 px-4 py-1.5 text-xs text-gray-500 dark:border-gray-800 dark:bg-gray-950/95 dark:text-gray-400">
      Tokens: {formatTokenCount(payload.chat.cumulative_input_tokens)} in / {formatTokenCount(payload.chat.cumulative_output_tokens)} out ·{" "}
      {formatCurrency(payload.chat.cumulative_cost_usd)}
    </p>
  )
}

function FileTreeEntry({
  node,
  openDirs,
  selectedFile,
  onToggleDir,
  onSelectFile,
  depth
}: {
  node: FileTreeNode
  openDirs: Set<string>
  selectedFile: string | null
  onToggleDir: (path: string) => void
  onSelectFile: (path: string) => void
  depth: number
}) {
  const indent = depth * 12
  if (node.type === "directory") {
    const open = openDirs.has(node.path)
    return (
      <div>
        <button
          className="flex w-full items-center gap-1 px-2 py-0.5 text-left text-xs text-gray-600 hover:bg-gray-100 dark:text-gray-400 dark:hover:bg-gray-800"
          onClick={() => onToggleDir(node.path)}
          style={{ paddingLeft: `${indent + 8}px` }}
          type="button"
        >
          <span aria-hidden="true" className="shrink-0 font-mono text-gray-400 dark:text-gray-500">
            {open ? "▾" : "▸"}
          </span>
          <span className="truncate font-medium">{node.name}</span>
        </button>
        {open ? (
          <div>
            {node.children.map((child) => (
              <FileTreeEntry
                depth={depth + 1}
                key={child.path}
                node={child}
                openDirs={openDirs}
                selectedFile={selectedFile}
                onSelectFile={onSelectFile}
                onToggleDir={onToggleDir}
              />
            ))}
          </div>
        ) : null}
      </div>
    )
  }

  const selected = selectedFile === node.path
  return (
    <button
      className={`flex w-full items-center gap-1 px-2 py-0.5 text-left text-xs ${selected ? "bg-brand/10 text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"}`}
      onClick={() => onSelectFile(node.path)}
      style={{ paddingLeft: `${indent + 8}px` }}
      title={node.path}
      type="button"
    >
      <span className="truncate font-mono">{node.name}</span>
    </button>
  )
}

const SPLITTER_HANDLE_CLASS =
  "absolute left-1/2 top-1/2 h-10 w-1 -translate-x-1/2 -translate-y-1/2 rounded-full bg-gray-400 opacity-0 transition-opacity group-hover:opacity-70 group-focus-visible:opacity-80 dark:bg-gray-500"

const CODING_DIFF_HEADER_CLASS =
  "sticky top-0 z-20 flex items-center gap-3 border-b border-gray-100 bg-gray-50 px-4 py-2 font-mono text-xs text-gray-600 dark:border-gray-800 dark:bg-gray-950 dark:text-gray-400"

// Shared markup for a draggable/clickable/keyboard-accessible pane splitter
// (Files tree and Diff file list use identical behavior via useResizableSplitter).
function SplitterHandle({
  label,
  maxWidth,
  valueNow,
  onClick,
  onKeyDown,
  onMouseDown
}: {
  label: string
  maxWidth: number
  valueNow: number
  onClick: () => void
  onKeyDown: (event: ReactKeyboardEvent<HTMLDivElement>) => void
  onMouseDown: (event: ReactMouseEvent<HTMLDivElement>) => void
}) {
  return (
    <div
      aria-label={label}
      aria-orientation="vertical"
      aria-valuemax={maxWidth}
      aria-valuemin={0}
      aria-valuenow={valueNow}
      className="group relative z-10 w-2 shrink-0 cursor-col-resize border-l border-r border-gray-200 outline-none transition-colors hover:bg-brand/10 focus-visible:bg-brand/10 dark:border-gray-700"
      onClick={onClick}
      onKeyDown={onKeyDown}
      onMouseDown={onMouseDown}
      role="separator"
      tabIndex={0}
      title={label}
    >
      <span className={SPLITTER_HANDLE_CLASS} />
    </div>
  )
}

function FileViewModeToggle({
  mode,
  onChange,
  rightLabelKey,
  sticky = ""
}: {
  mode: "raw" | "rendered"
  onChange: (mode: "raw" | "rendered") => void
  rightLabelKey: "file_view_rendered" | "file_view_preview"
  sticky?: string
}) {
  const { t } = useT("chat")
  return (
    <div className={`sticky top-0 z-10 flex ${sticky} justify-end border-b border-gray-200 bg-white px-3 py-2 dark:border-gray-700 dark:bg-gray-900`}>
      <div aria-label={t("file_view_mode")} className="flex max-w-full rounded border border-gray-300 dark:border-gray-700" role="group">
        {(["raw", "rendered"] as const).map((option) => (
          <button
            aria-pressed={mode === option}
            className={`min-w-0 px-3 py-1 text-xs first:rounded-l last:rounded-r focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-brand ${mode === option ? "bg-brand font-medium text-on-brand" : "text-gray-700 hover:bg-gray-50 dark:text-gray-200 dark:hover:bg-gray-800"}`}
            key={option}
            onClick={() => onChange(option)}
            type="button"
          >
            {t(option === "raw" ? "file_view_raw" : rightLabelKey)}
          </button>
        ))}
      </div>
    </div>
  )
}

function CodingFilesPanel({
  contextFindOpenerRef,
  payload,
  readOnly = false
}: {
  contextFindOpenerRef?: MutableRefObject<(() => boolean) | null>
  payload: ChatPayload
  readOnly?: boolean
}) {
  const { t } = useT("chat")
  const [view, setView] = useState<"files" | "diff">("files")
  const [diffMode, setDiffMode] = useState<"cumulative" | "turn">("cumulative")
  const [selectedFile, setSelectedFile] = useState<string | null>(null)
  const [selectedDiffFile, setSelectedDiffFile] = useState<string | null>(null)
  const [selectedRef, setSelectedRef] = useState<string>("")
  const [openDirs, setOpenDirs] = useState<Set<string>>(new Set())
  const [findOpen, setFindOpen] = useState(false)
  const [findQuery, setFindQuery] = useState("")
  const [activeFindIndex, setActiveFindIndex] = useState(0)
  const [fileViewSelection, setFileViewSelection] = useState<{ key: string; mode: "raw" | "rendered" } | null>(null)
  const sourceScrollRef = useRef<HTMLDivElement | null>(null)
  // Below lg there's no room for a resizable side-by-side split (matches the
  // pre-splitter fixed grid, which only became two columns at lg:) -- the
  // Diff tab's file list falls back to a stacked, non-resizable layout.
  const isDesktopSplit = useMediaQuery("(min-width: 1024px)", true)
  const treeSplitter = useResizableSplitter({
    widthKey: CHAT_FILES_TREE_WIDTH_KEY,
    collapsedKey: CHAT_FILES_TREE_COLLAPSED_KEY,
    initialWidth: storedFilesTreeWidth,
    initialCollapsed: storedFilesTreeCollapsed,
    defaultWidth: CHAT_FILES_TREE_DEFAULT_WIDTH,
    snapClosedWidth: CHAT_FILES_TREE_SNAP_CLOSED_WIDTH,
    reopenWidth: CHAT_FILES_TREE_REOPEN_WIDTH,
    clampWidth: clampFilesTreeWidth
  })
  const diffFilesSplitter = useResizableSplitter({
    widthKey: CHAT_DIFF_FILES_WIDTH_KEY,
    collapsedKey: CHAT_DIFF_FILES_COLLAPSED_KEY,
    initialWidth: storedDiffFilesWidth,
    initialCollapsed: storedDiffFilesCollapsed,
    defaultWidth: CHAT_FILES_TREE_DEFAULT_WIDTH,
    snapClosedWidth: CHAT_FILES_TREE_SNAP_CLOSED_WIDTH,
    reopenWidth: CHAT_FILES_TREE_REOPEN_WIDTH,
    clampWidth: clampFilesTreeWidth
  })

  const filesPath = payload.paths.app_coding_files_path
  const relayRefreshPath = payload.paths.app_coding_relay_refresh_path
  const commitsPath = payload.paths.app_coding_commits_path
  const fileContentBasePath = payload.paths.app_coding_file_path
  const filePreviewBasePath = payload.paths.app_coding_file_preview_path
  const htmlPreviewPath = payload.paths.app_coding_html_preview_path
  const diffPath = payload.paths.app_coding_diff_path
  const agentBusy = Boolean(payload.chat.agent_busy ?? (payload as ChatPayload & { agent_busy?: boolean }).agent_busy)
  const [relayBackoffUntil, setRelayBackoffUntil] = useState(0)
  const relayBackoffActive = relayBackoffUntil > Date.now()
  const refetchInterval = relayBackoffActive ? false : agentBusy ? 3000 : 60_000
  const recordRelayUnavailable = useCallback((error: unknown) => {
    if (isCodingRelayUnavailable(error)) {
      const retryAfterMs = Math.max(5, error.retryAfter ?? 30) * 1000
      setRelayBackoffUntil((current) => Math.max(current, Date.now() + retryAfterMs))
    }
    throw error
  }, [])
  const codingQueryRetry = useCallback((failureCount: number, error: Error) => {
    return !isCodingRelayUnavailable(error) && failureCount < 3
  }, [])
  const retryRelay = useMutation({
    mutationFn: () => refreshCodingRelay(relayRefreshPath!),
    onSuccess: () => {
      setRelayBackoffUntil(Date.now() + 1_000)
    }
  })

  const relayRecoveryMessage = (error: unknown, loadingMessage: string) => {
    const recovery = codingRelayRecovery(error)
    if (recovery?.failed) {
      return (
        <div className="space-y-2 px-3 py-2 text-xs text-red-600 dark:text-red-400">
          <p>{t("coding_checkout_recovery_failed")}</p>
          <button
            className="rounded border border-red-300 px-2 py-1 font-medium hover:bg-red-50 disabled:opacity-50 dark:border-red-700 dark:hover:bg-red-950/40"
            disabled={!relayRefreshPath || retryRelay.isPending}
            onClick={() => retryRelay.mutate()}
            type="button"
          >
            {t(retryRelay.isPending ? "coding_checkout_retrying" : "coding_checkout_retry")}
          </button>
        </div>
      )
    }
    return <p className="px-3 py-2 text-xs text-gray-500 dark:text-gray-400">{loadingMessage}</p>
  }

  useEffect(() => {
    if (!relayBackoffActive) return

    const timeout = window.setTimeout(() => setRelayBackoffUntil(0), Math.max(0, relayBackoffUntil - Date.now()))
    return () => window.clearTimeout(timeout)
  }, [relayBackoffActive, relayBackoffUntil])

  const fileTree = useQuery({
    queryKey: ["coding_files", filesPath, selectedRef],
    queryFn: () => fetchCodingFileTree(filesPath!, selectedRef || null).catch(recordRelayUnavailable),
    enabled: !!filesPath && !relayBackoffActive,
    staleTime: 0,
    refetchInterval,
    retry: codingQueryRetry
  })

  const commits = useQuery({
    queryKey: ["coding_commits", commitsPath],
    queryFn: () => fetchCodingCommits(commitsPath!).catch(recordRelayUnavailable),
    enabled: !!commitsPath && !relayBackoffActive && !readOnly,
    staleTime: 0,
    refetchInterval,
    retry: codingQueryRetry
  })

  const fileContent = useQuery({
    queryKey: ["coding_file_content", fileContentBasePath, selectedFile, selectedRef],
    queryFn: () => fetchCodingFileContent(fileContentBasePath!, selectedFile!, selectedRef || null).catch(recordRelayUnavailable),
    enabled: !!fileContentBasePath && !!selectedFile && view === "files" && !relayBackoffActive,
    staleTime: 0,
    refetchInterval,
    retry: codingQueryRetry
  })

  const diffResult = useQuery({
    queryKey: ["coding_diff", diffPath, diffMode, selectedRef],
    queryFn: () => fetchCodingDiff(diffPath!, diffMode, selectedRef || null).catch(recordRelayUnavailable),
    enabled: !!diffPath && view === "diff" && !relayBackoffActive && !readOnly,
    staleTime: 0,
    refetchInterval,
    retry: codingQueryRetry
  })

  // The checkout relay is genuinely not up yet (not cloned/prepared, or the
  // worker briefly dropped) rather than a real failure -- recordRelayUnavailable
  // already schedules a background refresh and pauses refetch, so this state
  // just needs a "still on it" message instead of the hard error text.
  const fileTreeNotReady = fileTree.isError && isCodingRelayUnavailable(fileTree.error)
  const fileContentNotReady = fileContent.isError && isCodingRelayUnavailable(fileContent.error)
  const diffResultNotReady = diffResult.isError && isCodingRelayUnavailable(diffResult.error)

  function toggleDir(path: string) {
    setOpenDirs((prev) => {
      const next = new Set(prev)
      if (next.has(path)) next.delete(path)
      else next.add(path)
      return next
    })
  }

  const treeNodes = fileTree.data ? buildFileTree(fileTree.data.files) : []
  const fileRenderKind = fileContent.data?.preview_kind ?? null
  const fileViewKey = `${selectedFile ?? ""}\0${selectedRef}`
  const defaultFileViewMode = fileRenderKind === "image" || fileRenderKind === "pdf" ? "rendered" : "raw"
  const fileViewMode = fileViewSelection?.key === fileViewKey ? fileViewSelection.mode : defaultFileViewMode
  const setFileViewMode = (mode: "raw" | "rendered") => setFileViewSelection({ key: fileViewKey, mode })
  // HTML is never rendered until the user chooses Preview, and a selected
  // preview is only ever a frame on the isolated preview origin.
  const htmlPreviewActive = fileRenderKind === "html" && fileViewMode === "rendered" && !!htmlPreviewPath
  // Below lg there is no room for a tree beside the frame, so the tree steps
  // aside while a preview is open; switching back to Raw brings it back.
  const narrowHtmlPreview = htmlPreviewActive && !isDesktopSplit
  const fileText = fileContent.data?.content ?? ""
  const findMatches = useMemo(() => fileFindMatches(fileText, findQuery), [fileText, findQuery])
  const activeFindMatch = findMatches[activeFindIndex] ?? null
  const findTableMatches = findMatches.map((match, index) => ({ ...match, active: index === activeFindIndex }))
  const findCountLabel =
    findQuery.trim().length === 0
      ? t("context_find_ready")
      : findMatches.length === 0
        ? t("context_find_count_zero")
        : t("context_find_count", { current: activeFindIndex + 1, total: findMatches.length })
  const commitOptions = commits.data?.commits ?? []
  const diffFiles = diffResult.data?.diff ? parseCodingDiffFiles(diffResult.data.diff) : []
  const selectedDiff = selectedDiffFile ? diffFiles.find((file) => file.path === selectedDiffFile) || null : null
  const diffFileButtons = diffFiles.map((file) => (
    <button
      className={`flex w-full items-center gap-2 px-3 py-1.5 text-left font-mono text-xs hover:bg-brand/10 ${selectedDiff?.path === file.path ? "bg-brand/10 text-brand" : "text-gray-700 dark:text-gray-300"}`}
      key={file.path}
      onClick={() => setSelectedDiffFile(file.path)}
      title={`${file.path} (+${file.additions} -${file.deletions})`}
      type="button"
    >
      <CodingDiffStatusBadge status={file.status} />
      <span className="min-w-0 flex-1 truncate">{file.path}</span>
    </button>
  ))

  useEffect(() => {
    if (selectedDiffFile && !diffFiles.some((file) => file.path === selectedDiffFile)) {
      setSelectedDiffFile(null)
    }
  }, [diffFiles, selectedDiffFile])

  useEffect(() => {
    if (selectedFile && fileTree.data && !fileTree.data.files.includes(selectedFile)) {
      setSelectedFile(null)
    }
  }, [fileTree.data, selectedFile])

  const canFindInFile =
    view === "files" && fileViewMode === "raw" && Boolean(selectedFile) && fileContent.isSuccess && !fileContent.data?.binary && !fileContent.data?.too_large
  const openFind = useCallback(() => {
    if (!canFindInFile) return false
    setFindOpen(true)
    return true
  }, [canFindInFile])

  useEffect(() => {
    if (!contextFindOpenerRef) return

    contextFindOpenerRef.current = openFind
    return () => {
      if (contextFindOpenerRef.current === openFind) contextFindOpenerRef.current = null
    }
  }, [contextFindOpenerRef, openFind])

  useEffect(() => {
    setFindOpen(false)
    setFindQuery("")
    setActiveFindIndex(0)
  }, [selectedFile, selectedRef, view])

  useEffect(() => {
    if (fileViewMode === "rendered") setFindOpen(false)
  }, [fileViewMode])

  useEffect(() => {
    setActiveFindIndex(0)
  }, [findQuery])

  useEffect(() => {
    if (activeFindIndex >= findMatches.length) setActiveFindIndex(0)
  }, [activeFindIndex, findMatches.length])

  useEffect(() => {
    if (!activeFindMatch || !sourceScrollRef.current) return

    const row = sourceScrollRef.current.querySelector(`[data-source-line="${activeFindMatch.line}"]`)
    if (typeof row?.scrollIntoView === "function") row.scrollIntoView({ block: "center" })
  }, [activeFindMatch])

  function goToFindIndex(index: number) {
    if (findMatches.length === 0) return
    setActiveFindIndex((index + findMatches.length) % findMatches.length)
  }

  return (
    <div className="flex h-full min-h-0 flex-col">
      {readOnly ? null : (
        <div className="flex shrink-0 items-center gap-1 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
          <button
            className={`rounded px-2 py-1 text-xs font-medium ${view === "files" ? "bg-brand/10 text-brand" : "text-gray-600 hover:bg-gray-100 dark:text-gray-400 dark:hover:bg-gray-800"}`}
            onClick={() => setView("files")}
            type="button"
          >
            {t("view_files")}
          </button>
          <button
            className={`rounded px-2 py-1 text-xs font-medium ${view === "diff" ? "bg-brand/10 text-brand" : "text-gray-600 hover:bg-gray-100 dark:text-gray-400 dark:hover:bg-gray-800"}`}
            onClick={() => setView("diff")}
            type="button"
          >
            {t("view_diff")}
          </button>
          {view === "diff" && !selectedRef ? (
            <div className="ml-auto flex items-center gap-1">
              <button
                className={`rounded px-2 py-1 text-xs ${diffMode === "cumulative" ? "font-semibold text-gray-900 dark:text-gray-100" : "text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200"}`}
                onClick={() => setDiffMode("cumulative")}
                type="button"
              >
                {t("diff_tab_cumulative")}
              </button>
              <span aria-hidden="true" className="text-gray-300 dark:text-gray-600">
                ·
              </span>
              <button
                className={`rounded px-2 py-1 text-xs ${diffMode === "turn" ? "font-semibold text-gray-900 dark:text-gray-100" : "text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200"}`}
                onClick={() => setDiffMode("turn")}
                type="button"
              >
                {t("diff_tab_turn")}
              </button>
            </div>
          ) : null}
        </div>
      )}
      {readOnly ? null : (
        <div className="shrink-0 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
          <Select
            aria-label={t("commit_selector_label")}
            className="font-mono text-xs"
            onChange={(event) => {
              setSelectedRef(event.target.value)
              setSelectedFile(null)
              setSelectedDiffFile(null)
            }}
            value={selectedRef}
          >
            <option value="">{t("commit_selector_head")}</option>
            {commitOptions.map((commit) => (
              <option key={commit.sha} value={commit.sha}>
                {commit.sha.slice(0, 7)} · {commit.date.slice(0, 16)} · {truncateCommitMessage(commit.message)}
              </option>
            ))}
          </Select>
        </div>
      )}
      {findOpen ? (
        <ContextFindBar
          closeLabel={t("context_find_close")}
          countLabel={findCountLabel}
          hasResults={findMatches.length > 0}
          nextLabel={t("context_find_next")}
          placeholder={t("context_find_placeholder_file")}
          previousLabel={t("context_find_previous")}
          query={findQuery}
          onClose={() => setFindOpen(false)}
          onNext={() => goToFindIndex(activeFindIndex + 1)}
          onPrevious={() => goToFindIndex(activeFindIndex - 1)}
          onQueryChange={setFindQuery}
        />
      ) : null}

      {readOnly || view === "files" ? (
        <div className="flex min-h-0 flex-1">
          {treeSplitter.collapsed || narrowHtmlPreview ? null : (
            <div className="shrink-0 overflow-y-auto py-1" style={{ width: `${treeSplitter.width}px` }}>
              {fileTree.isPending || fileTreeNotReady ? (
                fileTreeNotReady ? (
                  relayRecoveryMessage(fileTree.error, t("coding_checkout_not_ready"))
                ) : (
                  <p className="px-3 py-2 text-xs text-gray-500 dark:text-gray-400">{t("files_loading")}</p>
                )
              ) : fileTree.isError ? (
                <p className="px-3 py-2 text-xs text-red-600 dark:text-red-400">{t("files_error")}</p>
              ) : treeNodes.length === 0 ? (
                <p className="px-3 py-2 text-xs text-gray-500 dark:text-gray-400">{t("files_empty")}</p>
              ) : (
                treeNodes.map((node) => (
                  <FileTreeEntry
                    depth={0}
                    key={node.path}
                    node={node}
                    openDirs={openDirs}
                    selectedFile={selectedFile}
                    onSelectFile={setSelectedFile}
                    onToggleDir={toggleDir}
                  />
                ))
              )}
            </div>
          )}
          {narrowHtmlPreview ? null : (
            <SplitterHandle
              label={t("files_tree_resize")}
              maxWidth={CHAT_FILES_TREE_MAX_WIDTH}
              valueNow={treeSplitter.collapsed ? 0 : Math.round(treeSplitter.width)}
              onClick={treeSplitter.toggleCollapsed}
              onKeyDown={treeSplitter.resizeWithKeyboard}
              onMouseDown={treeSplitter.beginResize}
            />
          )}
          <div className={`min-w-0 flex-1 ${htmlPreviewActive ? "overflow-hidden" : "overflow-y-auto"}`} ref={sourceScrollRef}>
            {!selectedFile ? (
              <p className="px-4 py-3 text-xs text-gray-500 dark:text-gray-400">{t("file_content_empty")}</p>
            ) : fileContent.isPending || fileContentNotReady ? (
              fileContentNotReady ? (
                relayRecoveryMessage(fileContent.error, t("coding_checkout_not_ready"))
              ) : (
                <p className="px-4 py-3 text-xs text-gray-500 dark:text-gray-400">{t("file_content_loading")}</p>
              )
            ) : fileContent.isError ? (
              <p className="px-4 py-3 text-xs text-red-600 dark:text-red-400">{t("file_content_error")}</p>
            ) : fileContent.data?.too_large ? (
              <p className="px-4 py-3 text-xs text-gray-500 dark:text-gray-400">{t("file_content_too_large")}</p>
            ) : fileRenderKind === "html" ? (
              <div className="flex h-full min-h-0 min-w-0 flex-col">
                {htmlPreviewPath ? (
                  <FileViewModeToggle mode={fileViewMode} onChange={setFileViewMode} rightLabelKey="file_view_preview" sticky="shrink-0" />
                ) : null}
                {htmlPreviewActive && selectedFile ? (
                  <div className="min-h-0 flex-1" data-testid="coding-html-preview">
                    <RepositoryHtmlPreview filePath={selectedFile} gitRef={selectedRef || null} key={fileViewKey} openPath={htmlPreviewPath!} />
                  </div>
                ) : (
                  <div className="min-h-0 flex-1 overflow-y-auto">
                    <SourceCodeTable
                      content={fileContent.data?.content ?? ""}
                      matches={findTableMatches}
                      path={selectedFile}
                      targetLine={null}
                      testId="coding-source-viewer"
                    />
                  </div>
                )}
              </div>
            ) : fileRenderKind ? (
              <div className="min-w-0">
                {fileRenderKind === "markdown" ? (
                  <FileViewModeToggle mode={fileViewMode} onChange={setFileViewMode} rightLabelKey="file_view_rendered" />
                ) : null}
                {fileViewMode === "raw" && fileRenderKind === "markdown" ? (
                  <SourceCodeTable
                    content={fileContent.data?.content ?? ""}
                    matches={findTableMatches}
                    path={selectedFile}
                    targetLine={null}
                    testId="coding-source-viewer"
                  />
                ) : fileRenderKind === "markdown" ? (
                  <Markdown className="min-w-0 overflow-x-auto px-4 py-3" text={fileContent.data?.content ?? ""} />
                ) : filePreviewBasePath ? (
                  <BinaryFilePreview
                    kind={fileRenderKind}
                    path={selectedFile}
                    src={codingFilePreviewUrl(filePreviewBasePath, selectedFile, selectedRef || null)}
                  />
                ) : null}
              </div>
            ) : fileContent.data?.binary ? (
              <p className="px-4 py-3 text-xs text-gray-500 dark:text-gray-400">{t("file_content_binary")}</p>
            ) : (
              <SourceCodeTable
                content={fileContent.data?.content ?? ""}
                matches={findTableMatches}
                path={selectedFile}
                targetLine={null}
                testId="coding-source-viewer"
              />
            )}
          </div>
        </div>
      ) : (
        <div className="min-h-0 flex-1">
          {diffResult.isPending || diffResultNotReady ? (
            diffResultNotReady ? (
              relayRecoveryMessage(diffResult.error, t("coding_checkout_not_ready"))
            ) : (
              <p className="px-4 py-3 text-xs text-gray-500 dark:text-gray-400">{t("diff_loading")}</p>
            )
          ) : diffResult.isError ? (
            <p className="px-4 py-3 text-xs text-red-600 dark:text-red-400">{t("diff_error")}</p>
          ) : !diffResult.data?.diff ? (
            <p className="px-4 py-3 text-xs text-gray-500 dark:text-gray-400">{t("diff_empty")}</p>
          ) : (
            <div className={isDesktopSplit ? "flex h-full min-h-0" : "flex h-full min-h-0 flex-col overflow-hidden"}>
              {isDesktopSplit ? (
                <>
                  {diffFilesSplitter.collapsed ? null : (
                    <div className="shrink-0 overflow-y-auto bg-gray-50 py-1 dark:bg-gray-950" style={{ width: `${diffFilesSplitter.width}px` }}>
                      {diffFileButtons}
                    </div>
                  )}
                  <SplitterHandle
                    label={t("diff_files_resize")}
                    maxWidth={CHAT_FILES_TREE_MAX_WIDTH}
                    valueNow={diffFilesSplitter.collapsed ? 0 : Math.round(diffFilesSplitter.width)}
                    onClick={diffFilesSplitter.toggleCollapsed}
                    onKeyDown={diffFilesSplitter.resizeWithKeyboard}
                    onMouseDown={diffFilesSplitter.beginResize}
                  />
                </>
              ) : (
                // Below the lg breakpoint there's no room for a side-by-side
                // resizable split (matches the pre-splitter fixed-grid
                // behavior, which only became two columns at lg:) -- stack the
                // file list above the diff content instead, each scrolling
                // independently within a shared max height so neither one can
                // push the other off screen.
                <div className="max-h-[40vh] shrink-0 overflow-y-auto border-b border-gray-200 bg-gray-50 py-1 dark:border-gray-700 dark:bg-gray-950">
                  {diffFileButtons}
                </div>
              )}
              <div className="relative isolate min-w-0 flex-1 overflow-x-hidden overflow-y-auto" data-testid="coding-diff-content">
                {selectedDiff ? (
                  <>
                    <div className={CODING_DIFF_HEADER_CLASS} data-testid="coding-diff-selected-file-header">
                      <span className="min-w-0 flex-1 truncate">{selectedDiff.path}</span>
                      <span>+{selectedDiff.additions}</span>
                      <span>-{selectedDiff.deletions}</span>
                    </div>
                    <div className="relative z-0 overflow-hidden" data-testid="coding-diff-table-body">
                      <UnifiedDiffViewer diff={selectedDiff.patch} path={selectedDiff.path} testId="coding-diff-viewer" />
                    </div>
                  </>
                ) : (
                  <div className="flex h-full min-h-[16rem] items-center justify-center p-4 text-sm text-text-secondary">{t("source_select_diff_file")}</div>
                )}
              </div>
            </div>
          )}
        </div>
      )}
    </div>
  )
}

type FileRenderKind = "markdown" | "image" | "pdf" | "html"

function BinaryFilePreview({ kind, path, src }: { kind: Exclude<FileRenderKind, "markdown" | "html">; path: string; src: string }) {
  if (kind === "pdf") {
    return <iframe className="h-[70vh] min-h-80 w-full border-0" src={src} title={path} />
  }

  return <img alt={path} className="mx-auto block max-h-[70vh] max-w-full object-contain p-3" src={src} />
}

type CodingDiffFile = {
  path: string
  patch: string
  status: "added" | "modified" | "removed" | "renamed"
  additions: number
  deletions: number
}

function truncateCommitMessage(message: string) {
  return message.length > 72 ? `${message.slice(0, 69)}...` : message
}

function fileFindMatches(content: string, query: string): SourceCodeMatch[] {
  const needle = query.trim()
  if (!needle) return []

  const lowerNeedle = needle.toLowerCase()
  const matches: SourceCodeMatch[] = []
  content.split("\n").forEach((line, index) => {
    const lowerLine = line.toLowerCase()
    let cursor = 0
    while (cursor <= lowerLine.length) {
      const foundAt = lowerLine.indexOf(lowerNeedle, cursor)
      if (foundAt < 0) break
      matches.push({ line: index + 1, start: foundAt, end: foundAt + needle.length })
      cursor = foundAt + Math.max(lowerNeedle.length, 1)
    }
  })
  return matches
}

function isCodingRelayUnavailable(error: unknown): error is ApiError {
  return error instanceof ApiError && error.code === "relay_unavailable"
}

function codingRelayRecovery(error: unknown): { status?: string; attempt?: number; failed?: boolean } | null {
  if (!isCodingRelayUnavailable(error) || !error.payload || typeof error.payload !== "object") return null
  const recovery = (error.payload as { error?: { recovery?: unknown } }).error?.recovery
  return recovery && typeof recovery === "object" ? (recovery as { status?: string; attempt?: number; failed?: boolean }) : null
}

function UnifiedDiffViewer({ diff, path, testId }: { diff: string; path?: string; testId?: string }) {
  return <UnifiedDiffTable file={{ path: path ?? "diff", patch: diff }} testId={testId} />
}

function CodingDiffStatusBadge({ status }: { status: CodingDiffFile["status"] }) {
  const styles: Record<CodingDiffFile["status"], string> = {
    added: "bg-emerald-100 text-emerald-700 dark:bg-emerald-950/60 dark:text-emerald-200",
    modified: "bg-amber-100 text-amber-700 dark:bg-amber-950/60 dark:text-amber-200",
    removed: "bg-red-100 text-red-700 dark:bg-red-950/60 dark:text-red-200",
    renamed: "bg-info/10 text-info"
  }
  const labels: Record<CodingDiffFile["status"], string> = { added: "A", modified: "M", removed: "D", renamed: "R" }

  return <span className={`inline-flex h-5 w-5 shrink-0 items-center justify-center rounded text-2xs font-semibold ${styles[status]}`}>{labels[status]}</span>
}

function parseCodingDiffFiles(diff: string): CodingDiffFile[] {
  const rawLines = diff.replace(/\r\n/g, "\n").split("\n")
  const sections: string[][] = []
  let current: string[] = []

  for (const line of rawLines) {
    if (line.startsWith("diff --git ") && current.length > 0) {
      sections.push(current)
      current = []
    }
    if (line || current.length > 0) current.push(line)
  }
  if (current.length > 0) sections.push(current)

  return sections.map((lines) => {
    const patch = lines.join("\n").replace(/\n$/, "")
    const parsedLines = parseUnifiedDiff(patch)
    const additions = parsedLines.filter((line) => line.kind === "add").length
    const deletions = parsedLines.filter((line) => line.kind === "delete").length
    return {
      additions,
      deletions,
      patch,
      path: codingDiffPath(lines),
      status: codingDiffStatus(lines)
    }
  })
}

function codingDiffPath(lines: string[]) {
  const renameTo = lines.find((line) => line.startsWith("rename to "))?.replace(/^rename to /, "")
  if (renameTo) return renameTo

  const newPath = diffHeaderPath(lines.find((line) => line.startsWith("+++ ")))
  if (newPath) return newPath

  return diffHeaderPath(lines.find((line) => line.startsWith("--- "))) || diffGitPath(lines[0]) || "unknown"
}

function diffHeaderPath(line: string | undefined) {
  if (!line) return null
  const path = line.replace(/^(---|\+\+\+) /, "").trim()
  if (path === "/dev/null") return null
  return path.replace(/^[ab]\//, "")
}

function diffGitPath(line: string | undefined) {
  const match = line?.match(/^diff --git a\/(.+) b\/(.+)$/)
  return match?.[2] || match?.[1] || null
}

function codingDiffStatus(lines: string[]): CodingDiffFile["status"] {
  if (lines.some((line) => line.startsWith("new file mode "))) return "added"
  if (lines.some((line) => line.startsWith("deleted file mode "))) return "removed"
  if (lines.some((line) => line.startsWith("rename from ") || line.startsWith("rename to "))) return "renamed"
  return "modified"
}

export function routePrefix(pathname: string) {
  return pathname.startsWith("/app-shell") ? "/app-shell" : ""
}

function isPlainAnchorClick(event: ReactMouseEvent<HTMLAnchorElement>) {
  return event.button === 0 && !event.defaultPrevented && !event.metaKey && !event.altKey && !event.ctrlKey && !event.shiftKey
}
