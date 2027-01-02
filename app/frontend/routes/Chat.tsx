import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { PageHeading, SectionHeading } from "../components/Heading"
import type { Step } from "react-joyride"
import type {
  CSSProperties,
  FormEvent,
  KeyboardEvent,
  MouseEvent as ReactMouseEvent,
  MutableRefObject,
  ReactNode,
  TouchEvent as ReactTouchEvent,
  UIEvent,
  WheelEvent as ReactWheelEvent
} from "react"
import { lazy, Suspense, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import { ApiError } from "../api/client"
import { NoticeToast } from "../components/NoticeToast"
import { useTimeZones } from "../contexts/TimeZoneContext"
import { ProviderAvailabilityWarning } from "../components/ProviderAvailabilityWarning"
import { GeminiSetupSheet } from "../components/GeminiSetupSheet"
import { CopyableSlug } from "../components/CopyableSlug"
import { SlugHoverCard } from "../components/SlugHoverCard"
import { ChevronIcon } from "../components/ChevronIcon"
import { Button } from "../components/Button"
import { Select } from "../components/Select"
import {
  AnalyzingHint,
  annotationHoldLabel,
  annotationIdleHintKind,
  annotationShortcutLabel,
  formatClock,
  RECORDER_WARNING_SECONDS,
  shouldShowAnnotationSurfaceNote,
  useNativeRecorderHud,
  useWalkthroughRecorder,
  WalkthroughRecorderHUD
} from "../components/WalkthroughRecorder"
import {
  isWalkthroughVideoFile,
  MAX_WALKTHROUGH_BYTES,
  MAX_WALKTHROUGH_DURATION_SECONDS,
  measureVideoDuration,
  retryVideoWalkthrough,
  uploadVideoWalkthrough,
  type VideoWalkthrough
} from "../api/videoWalkthroughs"
import { mergeChatPayloadUpdate, refreshRecentChats, updateChatUnread, updateRecentChatCache } from "../lib/chatCache"
import { useDismissiblePopup } from "../lib/useDismissiblePopup"
import { keepPreviousDataWithin } from "../lib/placeholderData"
import {
  branchChat,
  clearChatHistory,
  confirmChatProposal,
  confirmPendingAction,
  createChat,
  createCodingHandoff,
  createChatBookmark,
  createChatTopicBookmark,
  createLocalDaemonSession,
  createScratchpadItem,
  deleteScratchpadItem,
  deleteQueuedChatMessage,
  enqueueChatMessage,
  reorderScratchpadItems,
  patchChatGoal,
  updateScratchpadItem,
  fetchChat,
  fetchChatMedia,
  fetchChatMessages,
  fetchChatSearchMessages,
  removeChatAgent,
  updateChatAgent,
  fetchSharedChat,
  markChatRead,
  rejectChatProposal,
  rejectPendingAction,
  renameChat,
  retryChatTurn,
  searchChatEpics,
  searchChatJobs,
  searchChatProposals,
  sendChatMessage,
  shareChat,
  stopChat,
  pauseChatGoal,
  resumeChatGoal,
  stopChatGoal,
  cancelCodingCheckout,
  updateChatProposal,
  updateChatPinned,
  updateQueuedChatMessage,
  type ChatGoal,
  type ChatMode,
  type ChatBranchPayload,
  type ChatBookmark,
  type ChatMessageAttachmentInput,
  type ChatSearchMatch,
  type ChatCreatedPayload,
  type ChatMcpHealth,
  type ChatNavRecord,
  type ChatEpicDependencySearchResult,
  type ChatJobDependencySearchResult,
  type ChatMediaImage,
  type ChatMediaPayload,
  type ChatMediaSnapshot,
  type ChatMessageItem,
  type ChatPendingAction,
  type ChatPendingActionInline,
  type ChatPayload,
  type ChatProposal,
  type ChatProposalChild,
  type ChatProposalChildDependency,
  type ChatProposalDependency,
  type ChatProposalSearchResult,
  type ChatQueuedMessage,
  type ChatScratchpadItem,
  type ChatRenderItem,
  type ChatStructuredTool,
  type ChatSystemMessage,
  type ChatToolGroupItem,
  type ShareChatPayload,
  type SharedChatPayload
} from "../api/chats"
import { Avatar } from "../components/Avatar"
import { CloseIcon } from "../components/CloseIcon"
import { UnderlineTabs } from "../components/Tabs"
import { GearIcon } from "../components/GearIcon"
import { Input } from "../components/Input"
import { PinIcon } from "../components/PinIcon"
import { PencilIcon } from "./chat/icons"
import { newestPins, useChatPins, useHasPins } from "./chat/pins"
import { useChatBookmarks } from "./chat/bookmarks"
import { useT } from "../hooks/useT"
import { usePageTitle } from "../hooks/usePageTitle"
import { useCopyToClipboard } from "../hooks/useCopyToClipboard"
import { errorMessage } from "../lib/errorMessage"
import {
  type ChatQueryKey,
  CHAT_PROGRAMMATIC_SCROLL_SUPPRESSION_MS,
  CHAT_WORKSPACE_COLLAPSED_KEY,
  CHAT_WORKSPACE_MIN_WIDTH,
  CHAT_WORKSPACE_SPLIT_MIN_WIDTH,
  CHAT_WORKSPACE_TAB_KEY,
  CHAT_WORKSPACE_WIDTH_KEY
} from "./chat/constants"
import {
  findChatMessageAnchor,
  isMessageStreamAtBottom,
  isMessageStreamNearTop,
  messageIdFromHash,
  messageStreamNeedsOlderMessages,
  mobileHeaderScrollDeltaForMessageStream,
  scrollChatMessageIntoView,
  scrollMessageStreamToBottom
} from "./chat/messageStream"
import { appendSearch, chatDisplayTitle, currentRecentChat, formatCurrency, formatTokenCount, withRoutePrefix } from "./chat/utils"
import { keyboardVisualViewport } from "../lib/visualViewport"
import { AgentQuestions } from "./chat/AgentQuestions"
import { GroupChatParticipants } from "./chat/GroupChatParticipants"
import { ChatShareDialog } from "./chat/ChatShareDialog"
import { ChatMessage, SharedMessageRenderer, shouldAnimateMessageEntrance, ToolGroup } from "./chat/MessageCards"
import { AgentActivityIndicator, DayDivider, MessageTimestamp, SwitchingProviderIndicator, SystemMessagesToggle, TurnRetryIndicator } from "./chat/streamChrome"
import { Compose } from "./chat/Compose"
import { ThemePreviewModal } from "./chat/ThemePreviewModal"
import { routePrefix } from "../lib/routing"
import { useConnectionContext } from "../lib/connectionContext"
import type { ChatSystemCommandHandlers } from "./chat/composeTypes"
import {
  chatStreamItemsSignature,
  maxMessageId,
  mergeChatMessages,
  mergeMessageTail,
  oldestMessageId,
  renderItemKey,
  replaceProposalInMessages
} from "./chat/messageStreamItems"
import { PROPOSAL_UPDATED_EVENT, type ProposalUpdatedDetail } from "../lib/appEvents"
import { collapseDismissedScopedEventTurns, createChatRenderCache, injectTemporalMarkers, renderChatMessages } from "./chat/streamBuilders"
import { useMarkedRender } from "../lib/performanceMarkers"
import { useChatActions } from "./chat/actionContext"
import type { MobileChatTab, WorkspaceTab } from "./chat/workspaceTabs"
import { hasTabAttention, useWorkspaceTabAttention, workspaceTabBadge, type TabAttentionMap } from "./chat/workspaceTabAttention"
import {
  countIncomingVisibleMessages,
  formatMessageTimestamp,
  formatMessageTimestampExact,
  isAgentActive,
  isLowPrioritySystemMessage,
  retryTextByMessageId
} from "./chat/messageDisplay"
import {
  availableWorkspaceTabs,
  clampWorkspaceWidth,
  defaultWorkspaceTab,
  linkedWorkspaceTab,
  mobileChatTabLabel,
  requestedWorkspaceTab,
  storeWorkspacePreference,
  storedWorkspaceCollapsed,
  storedWorkspaceTab,
  storedWorkspaceWidth
} from "./chat/workspaceTabs"
import { SyrusTour } from "../components/SyrusTour"
import { useTour } from "../hooks/useTour"
import { normalizeChatPayload } from "../lib/entityStore"
import { subscribeToChatResourceEvents } from "../lib/actionCable"
import { useMobileChatHeaderControls } from "./chat/MobileChatHeaderContext"
import { ContextFindBar } from "../components/ContextFindBar"
import { useContextFindShortcut } from "../hooks/useContextFind"
import { MOBILE_CHROME_SURFACE_CLASS, MOBILE_CHROME_TOP_OVERLAP_CLASS } from "../components/mobileChrome"
const ChatWorkspacePanel = lazy(() => import("./chat/WorkspacePanels").then((module) => ({ default: module.ChatWorkspacePanel })))
const ChatSettingsDialog = lazy(() => import("./chat/WorkspacePanels").then((module) => ({ default: module.ChatSettingsDialog })))

const NON_INTERACTIVE_CHAT_TAP_SELECTOR = [
  "a",
  "button",
  "input",
  "textarea",
  "select",
  "summary",
  "[role='button']",
  "[role='menu']",
  "[role='menuitem']",
  "[role='tab']",
  "[contenteditable='true']",
  "[data-chat-interactive]"
].join(",")
const USER_SCROLL_INTENT_WINDOW_MS = 700
const MOBILE_CHAT_TOP_CHROME_FALLBACK_HEIGHT = 70

function UsageOverlay({ payload, mobile = false }: { payload: ChatPayload; mobile?: boolean }) {
  return (
    <p
      className={`${mobile ? "border-t" : "pointer-events-none absolute left-0 right-0 top-0 border-b"} border-gray-100 bg-white px-4 py-1.5 text-xs text-gray-500 dark:border-gray-800 dark:bg-gray-950 dark:text-gray-400`}
    >
      Tokens: {formatTokenCount(payload.chat.cumulative_input_tokens)} in / {formatTokenCount(payload.chat.cumulative_output_tokens)} out ·{" "}
      {formatCurrency(payload.chat.cumulative_cost_usd)}
    </p>
  )
}

function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" | "success" }) {
  const colors = {
    error: "border-red-200 bg-red-50 text-red-700 dark:border-red-800 dark:bg-red-950 dark:text-red-200",
    success: "border-green-200 bg-green-50 text-green-700 dark:border-green-800 dark:bg-green-950 dark:text-green-200",
    muted: "border-gray-200 bg-white text-gray-600 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300"
  }
  return <div className={`rounded border p-4 text-sm ${colors[tone]}`}>{children}</div>
}

export function ChatRoute() {
  const params = useParams()
  const location = useLocation()
  const id = params.id || ""
  const queryClient = useQueryClient()
  const { isDisconnected } = useConnectionContext()
  const queryKey = chatQueryKey(id, location.search)
  const prefix = routePrefix(location.pathname)
  const navigate = useNavigate()
  const viewportStyle = useChatVisualViewportStyle()
  const { t } = useT("chat")
  const chat = useQuery({
    queryKey,
    queryFn: async () => {
      const fetched = await fetchChat(id, location.search)
      normalizeChatPayload(fetched)
      const cached = queryClient.getQueryData<ChatPayload>(queryKey)
      if (!cached || !Array.isArray(cached.messages)) return fetched

      const merged = { ...fetched, messages: mergeMessageTail(cached.messages, fetched.messages) }
      normalizeChatPayload(merged)
      return merged
    },
    enabled: id.length > 0,
    staleTime: 0,
    refetchInterval: (query) => {
      if (document.visibilityState !== "visible") return false
      if (!isDisconnected) return false
      const data = query.state.data as ChatPayload | undefined
      return data && isAgentActive(data) ? 3_000 : 30_000
    },
    placeholderData: keepPreviousDataWithin(["chats", id], [0, 1])
  })
  const readOnly = chat.data?.chat.read_only === true
  const lastMessageAt = chat.data?.chat.last_message_at
  const [hasReadingAttention, setHasReadingAttention] = useState(() => document.visibilityState === "visible" && document.hasFocus())

  usePageTitle(chat.isSuccess ? chatDisplayTitle(chat.data.chat) : undefined)

  useEffect(() => {
    if (!chat.isSuccess || chat.data.chat.conversation_kind !== "group") return

    const currentUserId = chat.data.chat.current_user_id
    if (currentUserId == null || chat.data.chat.participants?.some((participant) => participant.id === currentUserId)) return

    navigate(`${prefix}/dashboard/jobs`, { replace: true })
  }, [chat.data, chat.isSuccess, navigate, prefix])

  useEffect(() => {
    const updateAttention = () => setHasReadingAttention(document.visibilityState === "visible" && document.hasFocus())
    const handleFocus = () => setHasReadingAttention(document.visibilityState === "visible")
    const handleBlur = () => setHasReadingAttention(false)

    document.addEventListener("visibilitychange", updateAttention)
    window.addEventListener("focus", handleFocus)
    window.addEventListener("blur", handleBlur)
    return () => {
      document.removeEventListener("visibilitychange", updateAttention)
      window.removeEventListener("focus", handleFocus)
      window.removeEventListener("blur", handleBlur)
    }
  }, [])

  useEffect(() => {
    if (!id || !chat.isSuccess || readOnly || !hasReadingAttention) return

    let cancelled = false
    let retryTimer: ReturnType<typeof setTimeout> | undefined
    const markRead = async (retry: boolean) => {
      try {
        await markChatRead(id)
        // Apply the successful response even if the route already moved on: the
        // server marked it read, and the sidebar no longer refetches on navigation.
        updateChatUnread(queryClient, Number(id), false)
      } catch {
        if (cancelled) return
        await queryClient.refetchQueries({ queryKey, exact: true })
        refreshRecentChats(queryClient)
        if (!retry) retryTimer = setTimeout(() => void markRead(true), 1_000)
      }
    }

    const debounceTimer = setTimeout(() => void markRead(false), 250)
    return () => {
      cancelled = true
      clearTimeout(debounceTimer)
      if (retryTimer) clearTimeout(retryTimer)
    }
  }, [chat.isSuccess, hasReadingAttention, id, lastMessageAt, queryClient, queryKey, readOnly])

  // Chat-scoped Action Cable subscription: message content and other
  // detail-only payloads (see ChatChannel, ChatMessage#broadcast_app_event)
  // only reach this tab while this Chat is the one being viewed. Navigating
  // to a different chat, or away from this page, releases it.
  useEffect(() => {
    if (!id) return

    const subscription = subscribeToChatResourceEvents(id, queryClient)
    return () => subscription.unsubscribe()
  }, [id, queryClient])

  return (
    <main
      aria-label={t("aria_chat")}
      className="relative flex h-full w-full flex-col gap-2 overflow-hidden pb-0 pl-1 pr-0 pt-0 sm:gap-2 sm:pb-0 sm:pl-2 sm:pr-0 sm:pt-0 lg:[height:100%]"
      style={viewportStyle}
    >
      {chat.isPending ? <PanelMessage>{t("loading_chat")}</PanelMessage> : null}
      {chat.isError ? <PanelMessage tone="error">{errorMessage(chat.error, t("error_load_chat"))}</PanelMessage> : null}
      {chat.isSuccess ? <ChatView key={id} chatId={id} payload={chat.data} prefix={prefix} queryKey={queryKey} /> : null}
    </main>
  )
}

export function SharedChatRoute() {
  const params = useParams()
  const token = params.token || ""
  const { t } = useT("chat")
  const chat = useQuery({
    queryKey: ["shared-chat", token],
    queryFn: () => fetchSharedChat(token),
    enabled: token.length > 0
  })
  usePageTitle(chat.isSuccess ? chat.data.chat.title || undefined : undefined)

  return (
    <main
      aria-label={t("shared_chat_fallback_title")}
      className="mx-auto flex h-full max-w-[64rem] flex-col gap-4 overflow-hidden p-3 sm:p-6"
      style={useChatVisualViewportStyle()}
    >
      {chat.isPending ? <PanelMessage>{t("loading_shared_chat")}</PanelMessage> : null}
      {chat.isError ? <PanelMessage tone="error">{errorMessage(chat.error, t("error_load_shared_chat"))}</PanelMessage> : null}
      {chat.isSuccess ? <SharedChatView payload={chat.data} token={token} /> : null}
    </main>
  )
}

function SharedChatView({ payload, token }: { payload: SharedChatPayload; token: string }) {
  const { t } = useT("chat")
  return (
    <div className="flex min-h-0 flex-1 flex-col gap-4">
      <header className="flex flex-wrap items-center justify-between gap-3 border-b border-gray-200 pb-3 dark:border-gray-700">
        <PageHeading className="max-w-full truncate" title={payload.chat.title || t("shared_chat_fallback_title")}>
          {payload.chat.title || t("shared_chat_fallback_title")}
        </PageHeading>
        <span className="rounded border border-brand/30 bg-brand/10 px-3 py-1 text-sm font-medium text-brand">{t("view_only")}</span>
      </header>
      <section className="min-h-0 flex-1 overflow-hidden rounded border border-gray-200 bg-white dark:border-gray-700 dark:bg-gray-950">
        <ReadOnlyMessageStream payload={payload} token={token} />
      </section>
    </div>
  )
}

function ReadOnlyMessageStream({ payload, token }: { payload: SharedChatPayload; token: string }) {
  const renderCache = useRef(createChatRenderCache())
  const [messages, setMessages] = useState(payload.messages)
  const [beforeId, setBeforeId] = useState(payload.before_id)
  const [hasMoreOlder, setHasMoreOlder] = useState(payload.has_more_older)
  const pagePayload = useMemo(() => ({ ...payload, messages, before_id: beforeId, has_more_older: hasMoreOlder }), [beforeId, hasMoreOlder, messages, payload])
  const items = useMemo(() => renderChatMessages(messages, renderCache.current), [messages])
  const placeholderPayload = useMemo(() => sharedChatRenderPayload(pagePayload), [pagePayload])
  const { t } = useT("chat")
  const loadOlder = useMutation({
    mutationFn: () => fetchSharedChat(token, beforeId),
    onSuccess: (page) => {
      setMessages((current) => mergeChatMessages(page.messages, current))
      setBeforeId(page.before_id)
      setHasMoreOlder(page.has_more_older)
    }
  })

  useEffect(() => {
    setMessages(payload.messages)
    setBeforeId(payload.before_id)
    setHasMoreOlder(payload.has_more_older)
  }, [payload])

  if (items.length === 0) {
    return (
      <div
        className="flex h-full min-h-0 items-center justify-center overflow-y-auto p-4 text-sm text-gray-500 dark:text-gray-400"
        data-testid="chat-message-stream"
      >
        {t("no_shared_chat_messages")}
      </div>
    )
  }

  return (
    <div className="h-full min-h-0 space-y-4 overflow-x-hidden overflow-y-auto p-3 sm:p-4" data-testid="chat-message-stream">
      {hasMoreOlder ? (
        <div className="flex justify-center">
          <Button disabled={loadOlder.isPending} onClick={() => loadOlder.mutate()} size="sm" type="button" variant="secondary">
            {t("load_earlier_messages")}
          </Button>
        </div>
      ) : null}
      {items.map((item) =>
        item.type === "tool_group" ? (
          <SharedMessageRenderer compact key={renderItemKey(item)} readOnly>
            <ToolGroup chatSessionId={payload.chat.id} item={item} payload={placeholderPayload} />
          </SharedMessageRenderer>
        ) : (
          <ChatMessage
            item={item}
            key={renderItemKey(item)}
            payload={placeholderPayload}
            prefix=""
            queryKey={chatQueryKey(payload.chat.id, "")}
            readOnly
            onNotice={() => undefined}
          />
        )
      )}
    </div>
  )
}

function sharedChatRenderPayload(payload: SharedChatPayload): ChatPayload {
  return {
    chat: {
      id: payload.chat.id,
      title: payload.chat.title,
      title_pending: false,
      pinned: false,
      pinned_context: null,
      chat_provider: "claude",
      chat_path: `/chats/shared/${payload.chat.id}`,
      repository: null,
      stop_requested_at: null,
      cumulative_input_tokens: 0,
      cumulative_output_tokens: 0,
      cumulative_cost_usd: 0
    },
    chat_available: false,
    chat_provider_display_name: "Claude",
    switching_provider: false,
    has_more_older: payload.has_more_older,
    active_goal: null,
    attached_coding_job: null,
    messages: payload.messages,
    bookmarks: [],
    recent_chats: [],
    pending_actions: [],
    agent_questions: [],
    queued_messages: [],
    scratchpad_items: [],
    video_walkthroughs: [],
    preview_panels: payload.preview_panels ?? [],
    workspace_tabs: [],
    documents_in_scope: [],
    whiteboard: { version: 1, elements: [], appState: {}, files: {} },
    paths: {
      credentials_path: "/credentials",
      repositories_path: "/repositories",
      app_messages_path: "",
      app_message_path: "",
      app_rename_path: "",
      app_clear_path: "",
      app_branch_path: "",
      app_share_path: "",
      app_enqueue_message_path: "",
      app_scheduled_messages_path: "",
      app_stop_path: "",
      app_daemon_connection_path: "",
      app_create_coding_handoff_path: "",
      app_switch_provider_path: "",
      app_bookmarks_path: "",
      app_video_walkthroughs_path: "",
      app_whiteboard_path: "",
      app_scratchpad_reorder_path: ""
    },
    gemini_configured: false,
    coding_mode_enabled: false,
    local_mode_enabled: false,
    local_tunnel_connected: false
  }
}

function useChatVisualViewportStyle() {
  const readHeight = () => {
    const viewport = keyboardVisualViewport()
    return viewport ? Math.round(viewport.height) : null
  }
  const [height, setHeight] = useState(readHeight)

  useEffect(() => {
    if (typeof window === "undefined" || !window.visualViewport) return

    const viewport = window.visualViewport
    const updateHeight = () => setHeight(readHeight())
    updateHeight()
    viewport.addEventListener("resize", updateHeight)
    viewport.addEventListener("scroll", updateHeight)
    return () => {
      viewport.removeEventListener("resize", updateHeight)
      viewport.removeEventListener("scroll", updateHeight)
    }
  }, [])

  if (height == null) return undefined

  return { "--chat-visual-viewport-height": `${height}px` } as CSSProperties
}

export function chatQueryKey(id: string | number, search: string): ChatQueryKey {
  return ["chats", String(id), search] as const
}

type BookmarkTarget = {
  messageId: number
  requestId: number
}

function ChatView({ chatId, payload, prefix, queryKey }: { chatId: string; payload: ChatPayload; prefix: string; queryKey: ChatQueryKey }) {
  const [notice, setNotice] = useState<string | null>(payload.message || null)
  const [settingsOpen, setSettingsOpen] = useState(false)

  return (
    <div className="flex min-h-0 flex-1 flex-col gap-2">
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />

      {!payload.chat_available ? (
        <UnavailableChatNotice prefix={prefix} provider={payload.chat_provider_display_name || "AI provider"} />
      ) : (
        <ChatWorkspace
          chatId={chatId}
          payload={payload}
          prefix={prefix}
          queryKey={queryKey}
          onNotice={setNotice}
          settingsOpen={settingsOpen}
          onSettingsOpenChange={setSettingsOpen}
        />
      )}

      <ThemePreviewModal chatId={chatId} prefix={prefix} />
    </div>
  )
}

function UnavailableChatNotice({ prefix, provider }: { prefix: string; provider: string }) {
  const { t } = useT("chat")
  const isDesktopChrome = useMediaQuery("(min-width: 1024px)", true)
  const { revealHeader, topInset } = useMobileChatHeaderControls()
  const mobileStyle = !isDesktopChrome
    ? ({ paddingTop: `calc(var(--mobile-chat-app-header-height,0px) + ${topInset}px + 0.75rem)` } as CSSProperties)
    : undefined

  useLayoutEffect(() => {
    revealHeader()
  }, [revealHeader])

  return (
    <div className="min-h-0 flex-1 overflow-y-auto p-2 sm:p-4" data-testid="unavailable-chat-shell" style={mobileStyle}>
      <section className="rounded border border-amber-200 bg-white p-6 text-sm text-amber-900 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-100">
        <div className="font-semibold">{t("credentials_required_title", { provider })}</div>
        <p className="mt-1">
          {t("credentials_required_body_prefix", { provider })}{" "}
          <Link className="underline hover:no-underline" to={withRoutePrefix("/credentials", prefix)}>
            {t("credentials_required_link")}
          </Link>{" "}
          {t("credentials_required_body_suffix")}
        </p>
      </section>
    </div>
  )
}

type OlderMessageRequester = (options: { preserveScroll: boolean }) => boolean
type ContextFindOpener = () => boolean
type ContextFindSurface = "chat" | "workspace"
type OlderMessagesRequest = {
  before: number
  chatId: string
  path: string
}

export function contextFindSurface({
  activeSurface,
  isDesktop,
  panelCollapsed,
  showMobileChatColumn
}: {
  activeSurface: ContextFindSurface
  isDesktop: boolean
  panelCollapsed: boolean
  showMobileChatColumn: boolean
}): ContextFindSurface {
  if (!isDesktop) return showMobileChatColumn ? "chat" : "workspace"
  if (panelCollapsed) return "chat"
  return activeSurface
}

function localChatFindMatches(messages: ChatMessageItem[], query: string, { includeSystem = false }: { includeSystem?: boolean } = {}): ChatSearchMatch[] {
  const needle = query.trim().toLowerCase()
  if (!needle) return []

  return messages
    .filter((message) => {
      if (message.role === "user" || message.role === "assistant") return true
      return includeSystem && message.role === "system"
    })
    .filter((message) => message.text.toLowerCase().includes(needle))
    .map((message) => ({
      message_id: message.id,
      role: message.role,
      snippet: message.text,
      created_at: message.created_at ?? null
    }))
}

function mergeChatFindMatches(localMatches: ChatSearchMatch[], remoteMatches: ChatSearchMatch[]) {
  const seen = new Set<number>()
  const merged: ChatSearchMatch[] = []

  for (const match of [...localMatches, ...remoteMatches]) {
    if (seen.has(match.message_id)) continue
    seen.add(match.message_id)
    merged.push(match)
  }

  return merged
}

function toolGroupReferencesMedia(group: ChatToolGroupItem): boolean {
  return group.calls.some((call) => {
    const media = call.raw_payload && typeof call.raw_payload === "object" ? (call.raw_payload as Record<string, unknown>).media : null
    return (Array.isArray(media) && media.length > 0) || (call.nested?.some((nestedGroup) => toolGroupReferencesMedia(nestedGroup)) ?? false)
  })
}

function chatRenderMarkerMetadata(messages: ChatMessageItem[], renderedRows: number, streaming: boolean, loadingOlder: boolean) {
  let totalCharacters = 0
  let largestMessageSize = 0
  let largestResultSize = 0

  for (const message of messages) {
    const messageSize = message.text?.length || 0
    totalCharacters += messageSize
    largestMessageSize = Math.max(largestMessageSize, messageSize)
    if (message.role !== "tool_result") continue
    const record =
      message.content && typeof message.content === "object" && !Array.isArray(message.content) ? (message.content as Record<string, unknown>) : null
    const result = record?.content ?? record?.result
    const resultSize = typeof result === "string" ? result.length : 0
    totalCharacters += resultSize
    largestResultSize = Math.max(largestResultSize, resultSize)
  }

  return {
    loaded_message_count: messages.length,
    total_character_count: totalCharacters,
    largest_message_size: largestMessageSize,
    largest_result_size: largestResultSize,
    rendered_row_count: renderedRows,
    streaming,
    loading_older: loadingOlder
  }
}

function ScopedEventAuditRow({ event, prefix, children }: { event: NonNullable<ChatMessageItem["scoped_event_turn"]>; prefix: string; children: ReactNode }) {
  const { t } = useT("chat")
  const { user: timeZone } = useTimeZones()
  const [expanded, setExpanded] = useState(false)
  const subject = event.subject
  const timestamp = event.created_at ? formatMessageTimestamp(event.created_at, timeZone) : null

  return (
    <section
      className="min-w-0 rounded-lg border border-gray-200 bg-gray-50/70 text-sm text-gray-600 dark:border-gray-700 dark:bg-gray-900/60 dark:text-gray-300"
      data-testid={`scoped-event-audit-${event.id}`}
    >
      <button
        aria-controls={`scoped-event-details-${event.id}`}
        aria-expanded={expanded}
        className="flex min-h-10 w-full min-w-0 items-center gap-2 overflow-hidden px-3 py-2 text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
        onClick={() => setExpanded((value) => !value)}
        type="button"
      >
        <ChevronIcon className={`h-3.5 w-3.5 shrink-0 transition-transform ${expanded ? "rotate-90" : ""}`} />
        <span className="shrink-0 font-medium">{t("scoped_event_audit.automation")}</span>
        <span aria-hidden="true" className="shrink-0">
          ·
        </span>
        <span className="min-w-0 truncate">
          {subject ? (
            <Link className="font-medium text-brand hover:underline" onClick={(event) => event.stopPropagation()} to={`${prefix}${subject.path}`}>
              {t("scoped_event_audit.subject_checked", { subject: subject.label })}
            </Link>
          ) : (
            t("scoped_event_audit.generic_checked")
          )}
        </span>
        <span aria-hidden="true" className="shrink-0">
          ·
        </span>
        <span className="shrink-0">{t("scoped_event_audit.no_update_needed")}</span>
        {timestamp ? (
          <time
            className="ml-auto shrink-0 text-xs text-gray-400 dark:text-gray-500"
            dateTime={event.created_at ?? undefined}
            title={formatMessageTimestampExact(event.created_at!, timeZone)}
          >
            {timestamp}
          </time>
        ) : null}
      </button>
      {expanded ? (
        <div className="space-y-4 border-t border-gray-200 p-3 dark:border-gray-700" id={`scoped-event-details-${event.id}`}>
          {children}
          <div className="rounded-md bg-gray-100 px-3 py-2 text-xs text-gray-600 dark:bg-gray-800 dark:text-gray-300">
            <span className="font-medium">{t("scoped_event_audit.dismissal_reason")}</span> {event.dismissal_reason || t("scoped_event_audit.no_reason")}
          </div>
        </div>
      ) : null}
    </section>
  )
}

function MessageStream({
  bookmarkTarget,
  contextFindOpenerRef,
  olderMessageRequesterRef,
  onCanLoadOlderChange,
  onFindOpenChange,
  payload,
  prefix,
  queryKey,
  onNotice,
  onSelectWorkspaceTab
}: {
  bookmarkTarget: BookmarkTarget | null
  contextFindOpenerRef?: MutableRefObject<ContextFindOpener | null>
  olderMessageRequesterRef?: MutableRefObject<OlderMessageRequester | null>
  onCanLoadOlderChange?: (canLoad: boolean) => void
  onFindOpenChange?: (open: boolean) => void
  payload: ChatPayload
  prefix: string
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
  onSelectWorkspaceTab?: (confirmedJobCount: number) => void
}) {
  const { user: userTimeZone } = useTimeZones()
  const location = useLocation()
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const search = queryKey[2]
  const mobileHeader = useMobileChatHeaderControls()
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)
  const streamRef = useRef<HTMLDivElement | null>(null)
  const lastScrollTopRef = useRef(0)
  const lastUserScrollIntentAtRef = useRef(0)
  const suppressMobileHeaderScrollUntilRef = useRef(0)
  const atBottomRef = useRef(true)
  const streamChatIdRef = useRef(payload.chat.id)
  const maxPayloadMessageIdRef = useRef(maxMessageId(payload.messages))
  // Frozen at mount / chat switch — the boundary between "history" and "new".
  const entranceBaselineMessageIdRef = useRef(maxMessageId(payload.messages))
  const bookmarkLoadBeforeRef = useRef<number | null>(null)
  const preserveScrollAfterOlderLoadRef = useRef<{ scrollHeight: number; scrollTop: number } | null>(null)
  const [newMessageCount, setNewMessageCount] = useState(0)
  const [olderMessages, setOlderMessages] = useState<ChatMessageItem[]>([])
  const [showSystemMessages, setShowSystemMessages] = useState(false)
  const [hasMoreOlder, setHasMoreOlder] = useState(payload.has_more_older)
  const [activeBookmarkTarget, setActiveBookmarkTarget] = useState<BookmarkTarget | null>(null)
  const [findOpen, setFindOpen] = useState(false)
  const [findQuery, setFindQuery] = useState("")
  const [activeFindIndex, setActiveFindIndex] = useState(0)
  const lastAutoSelectedFindSignatureRef = useRef<string | null>(null)
  const renderCacheRef = useRef(createChatRenderCache())
  const displayedMessages = useMemo(() => mergeChatMessages(olderMessages, payload.messages), [olderMessages, payload.messages])
  const agentQuestions = payload.agent_questions || []
  const activeQuestionEventIds = useMemo(
    () => new Set(agentQuestions.flatMap((question) => (question.chat_scoped_event_id ? [question.chat_scoped_event_id] : []))),
    [agentQuestions]
  )
  const displayedItems = useMemo(
    () => collapseDismissedScopedEventTurns(displayedMessages, renderChatMessages(displayedMessages, renderCacheRef.current), activeQuestionEventIds),
    [activeQuestionEventIds, displayedMessages]
  )
  const hiddenSystemMessageCount = useMemo(
    () => displayedItems.filter((item) => item.type !== "scoped_event_audit" && isLowPrioritySystemMessage(item)).length,
    [displayedItems]
  )
  const visibleItems = useMemo(
    () => (showSystemMessages ? displayedItems : displayedItems.filter((item) => item.type === "scoped_event_audit" || !isLowPrioritySystemMessage(item))),
    [displayedItems, showSystemMessages]
  )
  const streamItems = useMemo(() => injectTemporalMarkers(visibleItems, userTimeZone), [visibleItems, userTimeZone])
  const toolCardMedia = useQuery({
    queryKey: ["chat_media", String(payload.chat.id)],
    queryFn: () => fetchChatMedia(payload.chat.id),
    enabled: streamItems.some((item) => item.type === "tool_group" && toolGroupReferencesMedia(item))
  })
  const agentActive = isAgentActive(payload)
  const oldestId = oldestMessageId(displayedMessages)
  const payloadMessageIdsSignature = payload.messages.map((message) => message.id).join("|")
  const visibleItemsSignature = chatStreamItemsSignature(streamItems)
  const retryTextMap = useMemo(() => retryTextByMessageId(displayedMessages), [displayedMessages])
  const loadOlder = useMutation({
    mutationFn: ({ before, path }: OlderMessagesRequest) => fetchChatMessages(path, before),
    onSuccess: (page, request) => {
      if (request.chatId !== String(streamChatIdRef.current)) return

      setOlderMessages((current) => mergeChatMessages(page.messages, current))
      setHasMoreOlder(page.has_more_older)
    }
  })
  const renderMarkerMetadata = useMemo(
    () => chatRenderMarkerMetadata(displayedMessages, streamItems.length, agentActive, loadOlder.isPending),
    [agentActive, displayedMessages, loadOlder.isPending, streamItems.length]
  )
  useMarkedRender("chat.transcript.render_commit", {
    deps: [visibleItemsSignature, agentActive, loadOlder.isPending],
    metadata: renderMarkerMetadata,
    thresholdMs: 16,
    sampleRate: 0.2,
    maxPerSession: 20
  })
  useMarkedRender("chat.transcript.render_paint", {
    deps: [visibleItemsSignature, agentActive, loadOlder.isPending],
    metadata: renderMarkerMetadata,
    phase: "paint",
    thresholdMs: 32,
    sampleRate: 0.1,
    maxPerSession: 10
  })
  const findSearch = useMemo(() => {
    const params = new URLSearchParams({ chat_session_id: String(payload.chat.id), q: findQuery })
    return `?${params.toString()}`
  }, [findQuery, payload.chat.id])
  const findResults = useQuery({
    queryKey: ["chat-context-find", payload.chat.id, findQuery],
    queryFn: ({ signal }) => fetchChatSearchMessages(findSearch, { signal }),
    enabled: findOpen && findQuery.trim().length > 0
  })
  const localFindMatches = useMemo(
    () => localChatFindMatches(displayedMessages, findQuery, { includeSystem: showSystemMessages }),
    [displayedMessages, findQuery, showSystemMessages]
  )
  const findMatches = useMemo(() => mergeChatFindMatches(localFindMatches, findResults.data?.matches ?? []), [findResults.data?.matches, localFindMatches])
  const normalizedFindQuery = findQuery.trim()
  const findSelectionSignature = useMemo(() => {
    if (!normalizedFindQuery) return ""
    return `${normalizedFindQuery}\n${findMatches.map((match) => match.message_id).join("|")}`
  }, [findMatches, normalizedFindQuery])
  const findCountLabel =
    findQuery.trim().length === 0
      ? t("context_find_ready")
      : findResults.isPending && findMatches.length === 0
        ? t("context_find_searching")
        : findMatches.length === 0
          ? t("context_find_count_zero")
          : t("context_find_count", {
              current: activeFindIndex + 1,
              total: findResults.data?.has_more ? `${findMatches.length}+` : findMatches.length
            })

  useEffect(() => {
    // A confirmed/rejected/edited proposal only patches the React Query cache
    // (payload.messages, the latest tail); a card scrolled above that tail
    // lives in olderMessages instead and would otherwise never see the
    // update. Listen for the same event dispatched next to that cache patch
    // and apply it here too, regardless of which tab or user acted.
    function onProposalUpdated(event: Event) {
      const detail = (event as CustomEvent<ProposalUpdatedDetail>).detail
      if (!detail || detail.chatSessionId !== String(payload.chat.id)) return
      setOlderMessages((current) => replaceProposalInMessages(current, detail.proposal))
    }

    window.addEventListener(PROPOSAL_UPDATED_EVENT, onProposalUpdated)
    return () => window.removeEventListener(PROPOSAL_UPDATED_EVENT, onProposalUpdated)
  }, [payload.chat.id])

  const retryTurn = useMutation({
    mutationFn: (messageText: string) =>
      agentActive
        ? enqueueChatMessage(appendSearch(payload.paths.app_enqueue_message_path, search), messageText)
        : sendChatMessage(appendSearch(payload.paths.app_message_path, search), messageText),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, currentRecentChat(updated) || updated.chat, { prepend: true })
      onNotice(null)
    },
    onError: (error) => onNotice(errorMessage(error, t("retry_failed")))
  })
  const retryMessage = useCallback((text: string) => retryTurn.mutate(text), [retryTurn.mutate])

  const retryScheduledTurn = useMutation({
    mutationFn: () => {
      if (!payload.paths.app_retry_turn_path) throw new Error(t("retry_turn_unavailable"))

      return retryChatTurn(appendSearch(payload.paths.app_retry_turn_path, search))
    },
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, currentRecentChat(updated) || updated.chat, { prepend: true })
      onNotice(updated.message || t("retry_turn_started"))
    },
    onError: (error) => onNotice(errorMessage(error, t("retry_failed")))
  })

  const scrollToBottom = useCallback(() => {
    suppressMobileHeaderScrollUntilRef.current = Date.now() + CHAT_PROGRAMMATIC_SCROLL_SUPPRESSION_MS
    scrollMessageStreamToBottom(streamRef.current, { smooth: true })
    lastScrollTopRef.current = streamRef.current?.scrollTop ?? 0
    atBottomRef.current = true
    setNewMessageCount(0)
  }, [])

  const requestOlderMessages = useCallback(
    (options: { preserveScroll: boolean }) => {
      if (!hasMoreOlder || oldestId == null || loadOlder.isPending) return false

      const stream = streamRef.current
      preserveScrollAfterOlderLoadRef.current =
        options.preserveScroll && stream
          ? {
              scrollHeight: stream.scrollHeight,
              scrollTop: stream.scrollTop
            }
          : null
      loadOlder.mutate({ before: oldestId, chatId: String(payload.chat.id), path: payload.paths.app_messages_path })
      return true
    },
    [hasMoreOlder, loadOlder, oldestId, payload.chat.id, payload.paths.app_messages_path]
  )

  useEffect(() => {
    if (!olderMessageRequesterRef) return

    olderMessageRequesterRef.current = requestOlderMessages
    return () => {
      if (olderMessageRequesterRef.current === requestOlderMessages) olderMessageRequesterRef.current = null
    }
  }, [olderMessageRequesterRef, requestOlderMessages])

  const openFind = useCallback(() => {
    setFindOpen(true)
    return true
  }, [])

  const closeFind = useCallback(() => {
    setFindOpen(false)
    setFindQuery("")
    setActiveFindIndex(0)
    lastAutoSelectedFindSignatureRef.current = null
  }, [])

  useEffect(() => {
    if (!contextFindOpenerRef) return

    contextFindOpenerRef.current = openFind
    return () => {
      if (contextFindOpenerRef.current === openFind) contextFindOpenerRef.current = null
    }
  }, [contextFindOpenerRef, openFind])

  useEffect(() => {
    onFindOpenChange?.(findOpen)
    return () => onFindOpenChange?.(false)
  }, [findOpen, onFindOpenChange])

  const selectFindMatch = useCallback((match: ChatSearchMatch | null) => {
    if (!match) return
    if (match.role === "system") setShowSystemMessages(true)
    bookmarkLoadBeforeRef.current = null
    setActiveBookmarkTarget({ messageId: match.message_id, requestId: Date.now() })
  }, [])

  const goToFindIndex = useCallback(
    (index: number) => {
      if (findMatches.length === 0) return

      const nextIndex = (index + findMatches.length) % findMatches.length
      setActiveFindIndex(nextIndex)
      selectFindMatch(findMatches[nextIndex])
    },
    [findMatches, selectFindMatch]
  )

  useEffect(() => {
    if (!findOpen || !normalizedFindQuery) {
      lastAutoSelectedFindSignatureRef.current = null
      return
    }
    if (lastAutoSelectedFindSignatureRef.current === findSelectionSignature) return

    lastAutoSelectedFindSignatureRef.current = findSelectionSignature
    setActiveFindIndex(0)
    if (findMatches.length > 0) selectFindMatch(findMatches[0])
  }, [findMatches, findOpen, findSelectionSignature, normalizedFindQuery, selectFindMatch])

  useEffect(() => {
    onCanLoadOlderChange?.(hasMoreOlder && oldestId != null && !loadOlder.isPending)
  }, [hasMoreOlder, loadOlder.isPending, oldestId, onCanLoadOlderChange])

  const markUserScrollIntent = useCallback(() => {
    lastUserScrollIntentAtRef.current = Date.now()
  }, [])

  const requestOlderMessagesIfNearTop = useCallback(
    (stream: HTMLElement | null) => {
      if (stream && isMessageStreamNearTop(stream)) {
        requestOlderMessages({ preserveScroll: true })
      }
    },
    [requestOlderMessages]
  )

  const handleWheel = useCallback(
    (event: ReactWheelEvent<HTMLDivElement>) => {
      if (event.deltaY === 0) return

      markUserScrollIntent()
      if (event.deltaY < 0) requestOlderMessagesIfNearTop(event.currentTarget)
    },
    [markUserScrollIntent, requestOlderMessagesIfNearTop]
  )

  const handleTouchMove = useCallback(
    (event: ReactTouchEvent<HTMLDivElement>) => {
      markUserScrollIntent()
      requestOlderMessagesIfNearTop(event.currentTarget)
    },
    [markUserScrollIntent, requestOlderMessagesIfNearTop]
  )

  const handleScroll = useCallback(
    (event: UIEvent<HTMLDivElement>) => {
      const stream = event.currentTarget
      const previousScrollTop = lastScrollTopRef.current
      const mobileHeaderDelta = mobileHeaderScrollDeltaForMessageStream(stream, previousScrollTop)
      lastScrollTopRef.current = stream.scrollTop
      const now = Date.now()
      if (
        mobileHeaderDelta != null &&
        now >= suppressMobileHeaderScrollUntilRef.current &&
        now - lastUserScrollIntentAtRef.current <= USER_SCROLL_INTENT_WINDOW_MS
      ) {
        mobileHeader.reportScrollDelta(mobileHeaderDelta)
      }
      const atBottom = isMessageStreamAtBottom(stream)
      atBottomRef.current = atBottom
      if (atBottom) setNewMessageCount(0)
      if (isMessageStreamNearTop(stream)) {
        requestOlderMessages({ preserveScroll: true })
      }
    },
    [mobileHeader, requestOlderMessages]
  )

  const handleStreamClick = useCallback(
    (event: ReactMouseEvent<HTMLDivElement>) => {
      if (!mobileHeader.autoHideEnabled) return
      if (event.defaultPrevented) return
      if (event.target instanceof Element && event.target.closest(NON_INTERACTIVE_CHAT_TAP_SELECTOR)) return

      if (mobileHeader.hidden) {
        mobileHeader.revealHeader()
      } else {
        mobileHeader.hideHeader()
      }
    },
    [mobileHeader]
  )

  useEffect(() => {
    setOlderMessages([])
    setShowSystemMessages(false)
    setHasMoreOlder(payload.has_more_older)
    setNewMessageCount(0)
    setFindOpen(false)
    setFindQuery("")
    setActiveFindIndex(0)
    setActiveBookmarkTarget(null)
    loadOlder.reset()
    bookmarkLoadBeforeRef.current = null
    preserveScrollAfterOlderLoadRef.current = null
    atBottomRef.current = true
    lastScrollTopRef.current = 0
    lastUserScrollIntentAtRef.current = 0
    suppressMobileHeaderScrollUntilRef.current = 0
    streamChatIdRef.current = payload.chat.id
    maxPayloadMessageIdRef.current = maxMessageId(payload.messages)
    entranceBaselineMessageIdRef.current = maxMessageId(payload.messages)
  }, [payload.chat.id])

  useEffect(() => {
    if (olderMessages.length === 0) setHasMoreOlder(payload.has_more_older)
  }, [olderMessages.length, payload.has_more_older])

  useEffect(() => {
    if (streamChatIdRef.current !== payload.chat.id) {
      streamChatIdRef.current = payload.chat.id
      maxPayloadMessageIdRef.current = maxMessageId(payload.messages)
      return
    }

    const previousMaxMessageId = maxPayloadMessageIdRef.current
    const nextMaxMessageId = maxMessageId(payload.messages)
    if (previousMaxMessageId != null && nextMaxMessageId != null && nextMaxMessageId > previousMaxMessageId && !atBottomRef.current) {
      const incomingCount = countIncomingVisibleMessages(payload.messages, previousMaxMessageId, showSystemMessages)
      if (incomingCount > 0) setNewMessageCount((count) => count + incomingCount)
    }
    maxPayloadMessageIdRef.current = nextMaxMessageId
  }, [payload.chat.id, payloadMessageIdsSignature, showSystemMessages])

  useEffect(() => {
    if (!atBottomRef.current) return

    scrollMessageStreamToBottom(streamRef.current)
    lastScrollTopRef.current = streamRef.current?.scrollTop ?? 0
  }, [agentActive, visibleItemsSignature])

  useLayoutEffect(() => {
    const snapshot = preserveScrollAfterOlderLoadRef.current
    const stream = streamRef.current
    if (!snapshot || !stream) return

    stream.scrollTop = stream.scrollHeight - snapshot.scrollHeight + snapshot.scrollTop
    lastScrollTopRef.current = stream.scrollTop
    preserveScrollAfterOlderLoadRef.current = null
  }, [visibleItemsSignature])

  useEffect(() => {
    const stream = streamRef.current
    if (!stream || !messageStreamNeedsOlderMessages(stream)) return

    requestOlderMessages({ preserveScroll: false })
  }, [requestOlderMessages, visibleItemsSignature])

  useEffect(() => {
    if (!bookmarkTarget) return

    bookmarkLoadBeforeRef.current = null
    setActiveBookmarkTarget(bookmarkTarget)
  }, [bookmarkTarget?.messageId, bookmarkTarget?.requestId])

  useEffect(() => {
    const messageId = messageIdFromHash(location.hash)
    if (!messageId) return

    bookmarkLoadBeforeRef.current = null
    setActiveBookmarkTarget({ messageId, requestId: messageId })
  }, [location.hash, payload.chat.id])

  useEffect(() => {
    if (!activeBookmarkTarget) return

    const stream = streamRef.current
    if (!stream) return

    const target = findChatMessageAnchor(stream, activeBookmarkTarget.messageId)
    if (target) {
      scrollChatMessageIntoView(target)
      setActiveBookmarkTarget(null)
      return
    }

    if (!hasMoreOlder || oldestId == null) {
      setActiveBookmarkTarget(null)
      return
    }

    if (loadOlder.isPending || bookmarkLoadBeforeRef.current === oldestId) return

    bookmarkLoadBeforeRef.current = oldestId
    loadOlder.mutate({ before: oldestId, chatId: String(payload.chat.id), path: payload.paths.app_messages_path })
  }, [activeBookmarkTarget, hasMoreOlder, loadOlder, oldestId, payload.chat.id, payload.paths.app_messages_path, visibleItemsSignature])

  if (displayedItems.length === 0) {
    return (
      <div
        className="flex h-full min-h-0 flex-col gap-4 overflow-x-hidden overflow-y-auto p-4 text-sm text-gray-500 dark:text-gray-400"
        data-testid="chat-message-stream"
        onClick={handleStreamClick}
        onScroll={handleScroll}
        onTouchMove={handleTouchMove}
        onWheel={handleWheel}
        ref={streamRef}
        style={!isDesktop ? { paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" } : undefined}
      >
        <div className="flex flex-1 flex-col items-center justify-center gap-3">
          <div>{payload.chat.repository ? t("empty_with_repo") : t("empty_without_repo")}</div>
          <ChatTurnIndicator
            payload={payload}
            agentActive={agentActive}
            retryNowPending={retryScheduledTurn.isPending}
            onRetryNow={() => retryScheduledTurn.mutate()}
          />
        </div>
        {agentQuestions.length > 0 ? <AgentQuestions questions={agentQuestions} queryKey={queryKey} onNotice={onNotice} /> : null}
      </div>
    )
  }

  const mobileFindBarStyle = !isDesktop && findOpen ? { paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" } : undefined
  const messageStreamStyle = !isDesktop && !findOpen ? { paddingTop: "var(--mobile-chat-stream-top-breathing-room,1rem)" } : undefined

  return (
    <div className="relative flex h-full min-h-0 flex-col">
      {findOpen ? (
        <div className="shrink-0" data-testid="chat-context-find-bar" style={mobileFindBarStyle}>
          <ContextFindBar
            closeLabel={t("context_find_close")}
            countLabel={findCountLabel}
            hasResults={findMatches.length > 0}
            nextLabel={t("context_find_next")}
            placeholder={t("context_find_placeholder_chat")}
            previousLabel={t("context_find_previous")}
            query={findQuery}
            onClose={closeFind}
            onNext={() => goToFindIndex(activeFindIndex + 1)}
            onPrevious={() => goToFindIndex(activeFindIndex - 1)}
            onQueryChange={setFindQuery}
          />
        </div>
      ) : null}
      {
        // pb-* used to be a static guess sized for the composer's default
        // height. `--chat-composer-height` (set by ChatColumn from Compose's
        // ResizeObserver) tracks its actual rendered height, so typed lines,
        // attachment rows, etc. that grow the composer keep pushing this
        // padding down instead of letting the composer paint over history
        // that scrolling can't reveal. max() with the old static values
        // keeps the default (pre-measurement, or composer shorter than
        // assumed) case unchanged.
      }
      <div
        className={`h-full min-h-0 flex-1 overflow-x-hidden overflow-y-auto overscroll-contain p-2 pb-[max(9rem,calc(var(--chat-composer-height,0px)+3.5rem))] sm:p-4 sm:pb-[max(10rem,calc(var(--chat-composer-height,0px)+4rem))] ${isDesktop ? "pt-12 sm:pt-12" : ""}`}
        data-mobile-header-hidden={mobileHeader.hidden ? "true" : undefined}
        data-testid="chat-message-stream"
        onClick={handleStreamClick}
        onScroll={handleScroll}
        style={messageStreamStyle}
        onTouchMove={handleTouchMove}
        onWheel={handleWheel}
        ref={streamRef}
      >
        <div
          className={`space-y-4 ${isDesktop ? "" : "transition-transform duration-150 ease-out motion-reduce:transition-none"}`}
          data-mobile-header-hidden={mobileHeader.hidden ? "true" : undefined}
          data-testid="chat-message-stream-content"
          style={!isDesktop && mobileHeader.hidden ? { transform: "translateY(-2rem)" } : undefined}
        >
          {loadOlder.isPending ? <div className="text-center text-xs text-gray-400 dark:text-gray-500">{t("loading_older_messages")}</div> : null}
          {loadOlder.isError ? (
            <div className="text-center text-xs text-red-700 dark:text-red-300">{errorMessage(loadOlder.error, t("error_load_older_messages"))}</div>
          ) : null}
          {hiddenSystemMessageCount > 0 ? (
            <SystemMessagesToggle count={hiddenSystemMessageCount} expanded={showSystemMessages} onToggle={() => setShowSystemMessages((value) => !value)} />
          ) : null}
          {streamItems.map((item) =>
            item.type === "timestamp" ? (
              <MessageTimestamp fullDatetime={item.fullDatetime} key={renderItemKey(item)} time={item.time} />
            ) : item.type === "day_divider" ? (
              <DayDivider date={item.date} key={renderItemKey(item)} label={item.label} />
            ) : item.type === "scoped_event_audit" ? (
              <ScopedEventAuditRow event={item.event} key={renderItemKey(item)} prefix={prefix}>
                {item.items.map((original) =>
                  original.type === "tool_group" ? (
                    <SharedMessageRenderer compact key={renderItemKey(original)}>
                      <ToolGroup chatMedia={toolCardMedia.data} chatSessionId={payload.chat.id} item={original} payload={payload} />
                    </SharedMessageRenderer>
                  ) : (
                    <ChatMessage
                      animateIn={false}
                      item={original}
                      key={renderItemKey(original)}
                      payload={payload}
                      prefix={prefix}
                      queryKey={queryKey}
                      retryText={retryTextMap.get(original.id) ?? null}
                      retrying={retryTurn.isPending}
                      onNotice={onNotice}
                      onRetry={retryMessage}
                      onSelectWorkspaceTab={onSelectWorkspaceTab}
                    />
                  )
                )}
              </ScopedEventAuditRow>
            ) : item.type === "tool_group" ? (
              <SharedMessageRenderer compact key={renderItemKey(item)}>
                <ToolGroup chatMedia={toolCardMedia.data} chatSessionId={payload.chat.id} item={item} payload={payload} />
              </SharedMessageRenderer>
            ) : (
              <ChatMessage
                animateIn={shouldAnimateMessageEntrance(item.id, entranceBaselineMessageIdRef.current)}
                item={item}
                key={renderItemKey(item)}
                payload={payload}
                prefix={prefix}
                queryKey={queryKey}
                retryText={retryTextMap.get(item.id) ?? null}
                retrying={retryTurn.isPending}
                searchHighlight={findOpen && normalizedFindQuery && findMatches.some((match) => match.message_id === item.id) ? normalizedFindQuery : undefined}
                onNotice={onNotice}
                onRetry={retryMessage}
                onSelectWorkspaceTab={onSelectWorkspaceTab}
              />
            )
          )}
          {agentQuestions.length > 0 ? <AgentQuestions questions={agentQuestions} queryKey={queryKey} onNotice={onNotice} /> : null}
          <ChatTurnIndicator
            payload={payload}
            agentActive={agentActive}
            retryNowPending={retryScheduledTurn.isPending}
            onRetryNow={() => retryScheduledTurn.mutate()}
          />
        </div>
      </div>
      {newMessageCount > 0 ? (
        <button
          className="absolute left-1/2 -translate-x-1/2 rounded-full bg-gray-900 px-4 py-2 text-sm font-medium text-white shadow-lg hover:bg-gray-800 bottom-[max(5.5rem,calc(var(--chat-composer-height,0px)+0.75rem))] sm:bottom-[max(6rem,calc(var(--chat-composer-height,0px)+0.75rem))] dark:bg-gray-100 dark:text-gray-950 dark:hover:bg-gray-200"
          onClick={scrollToBottom}
          type="button"
        >
          {t("new_messages_button", { count: newMessageCount })}
        </button>
      ) : null}
      {!isDesktop && mobileHeader.hidden ? (
        <div
          className="pointer-events-none absolute inset-x-0 top-0 h-32 bg-gradient-to-b from-white/75 via-white/30 to-transparent backdrop-blur-md backdrop-saturate-150 dark:from-gray-950/75 dark:via-gray-950/30"
          data-testid="mobile-chat-hidden-header-scrim"
          style={{
            WebkitMaskImage: "linear-gradient(to bottom, black 0%, black 38%, rgba(0,0,0,0.72) 58%, rgba(0,0,0,0.28) 80%, transparent 100%)",
            maskImage: "linear-gradient(to bottom, black 0%, black 38%, rgba(0,0,0,0.72) 58%, rgba(0,0,0,0.28) 80%, transparent 100%)"
          }}
        />
      ) : null}
    </div>
  )
}

function switchingProviderLabel(payload: ChatPayload) {
  const provider = payload.chat.chat_provider ?? ""
  return payload.chat.chat_provider_options?.find((option) => option.value === provider)?.label || provider
}

function ChatTurnIndicator({
  payload,
  agentActive,
  retryNowPending = false,
  onRetryNow
}: {
  payload: ChatPayload
  agentActive: boolean
  retryNowPending?: boolean
  onRetryNow?: () => void
}) {
  const legacy = payload as ChatPayload & {
    agent_activity?: ChatPayload["chat"]["agent_activity"]
    agent_busy?: boolean
    turn_retry_state?: ChatPayload["chat"]["turn_retry_state"]
  }
  const retry = payload.chat.turn_retry_state ?? legacy.turn_retry_state
  if (retry && agentActive) return <TurnRetryIndicator retry={retry} retryNowPending={retryNowPending} onRetryNow={onRetryNow} />
  if (payload.switching_provider)
    return <SwitchingProviderIndicator provider={payload.chat.chat_provider ?? ""} providerLabel={switchingProviderLabel(payload)} />
  if (agentActive)
    return (
      <AgentActivityIndicator
        activity={payload.chat.agent_activity ?? legacy.agent_activity ?? null}
        running={Boolean(payload.chat.agent_busy ?? legacy.agent_busy)}
      />
    )

  return null
}

function useMediaQuery(query: string, defaultMatches: boolean) {
  const [matches, setMatches] = useState(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return defaultMatches

    return window.matchMedia(query).matches
  })

  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return

    const media = window.matchMedia(query)
    const updateMatches = () => setMatches(media.matches)
    updateMatches()

    if (typeof media.addEventListener === "function") {
      media.addEventListener("change", updateMatches)
      return () => media.removeEventListener("change", updateMatches)
    }

    media.addListener(updateMatches)
    return () => media.removeListener(updateMatches)
  }, [query])

  return matches
}

function mobileWorkspaceTabsVisible(payload: ChatPayload) {
  return payload.messages.length > 0 || payload.has_more_older || Boolean(payload.chat.turn_in_flight) || Boolean(payload.chat.agent_busy)
}

function initialWorkspacePanelState(payload: ChatPayload) {
  const storedCollapsed = storedWorkspaceCollapsed()
  if (payload.messages.length === 0 && !storedCollapsed) {
    return { collapsed: true, persistInitialState: false }
  }

  return { collapsed: storedCollapsed, persistInitialState: true }
}

function ChatWorkspace({
  chatId,
  payload,
  prefix,
  queryKey,
  onNotice,
  settingsOpen,
  onSettingsOpenChange
}: {
  chatId: string
  payload: ChatPayload
  prefix: string
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
  settingsOpen: boolean
  onSettingsOpenChange: (open: boolean) => void
}) {
  const location = useLocation()
  const actionClient = useQueryClient()
  const navigate = useNavigate()
  const initialLinkedTab = requestedWorkspaceTab(payload, location.search) || linkedWorkspaceTab(payload, location.hash)
  const [activeTab, setActiveTab] = useState<WorkspaceTab | null>(() => initialLinkedTab || storedWorkspaceTab() || defaultWorkspaceTab(payload))
  const [activeMobileTab, setActiveMobileTab] = useState<MobileChatTab>(() => initialLinkedTab || "chat")
  const [workspaceWidth, setWorkspaceWidth] = useState(storedWorkspaceWidth)
  const initialPanelStateRef = useRef<ReturnType<typeof initialWorkspacePanelState> | null>(null)
  if (initialPanelStateRef.current === null) {
    initialPanelStateRef.current = initialLinkedTab ? { collapsed: false, persistInitialState: false } : initialWorkspacePanelState(payload)
  }
  const [panelCollapsed, setPanelCollapsed] = useState(initialPanelStateRef.current.collapsed)
  const [bookmarkTarget, setBookmarkTarget] = useState<BookmarkTarget | null>(null)
  const [bookmarkPickerOpen, setBookmarkPickerOpen] = useState(false)
  const [activeFindSurface, setActiveFindSurface] = useState<ContextFindSurface>("chat")
  const [chatFindOpen, setChatFindOpen] = useState(false)
  const chatFindOpenerRef = useRef<ContextFindOpener | null>(null)
  const filesFindOpenerRef = useRef<ContextFindOpener | null>(null)
  const bookmarkRequestIdRef = useRef(0)
  const skipInitialPanelPersistenceRef = useRef(!initialPanelStateRef.current.persistInitialState)
  // Wider than AppChromeV2's own sidebar breakpoint — see CHAT_WORKSPACE_SPLIT_MIN_WIDTH.
  const isDesktop = useMediaQuery(`(min-width: ${CHAT_WORKSPACE_SPLIT_MIN_WIDTH}px)`, true)
  const { t } = useT("chat")
  const { autoHideEnabled: mobileHeaderAutoHideEnabled, revealHeader, topInset: mobileChatTopInset } = useMobileChatHeaderControls()
  const hasPins = useHasPins(payload.chat.id, queryKey[2])
  const availableTabs = availableWorkspaceTabs(payload, hasPins)
  const visibleWorkspaceTab = isDesktop ? (panelCollapsed ? null : activeTab) : activeMobileTab === "chat" ? null : activeMobileTab
  const { attention: tabAttention, notify: notifyTabAttention } = useWorkspaceTabAttention(payload, visibleWorkspaceTab)
  const showMobileWorkspaceTabs = initialLinkedTab !== null || mobileWorkspaceTabsVisible(payload)
  const showMobileChatColumn = activeMobileTab === "chat" || !showMobileWorkspaceTabs
  const mobileTabsAutoHideActive = !isDesktop && showMobileWorkspaceTabs && activeMobileTab === "chat" && mobileHeaderAutoHideEnabled
  const mobileWorkspacePanelStyle =
    !isDesktop && !showMobileChatColumn
      ? ({ paddingTop: `calc(var(--mobile-chat-app-header-height,0px) + ${mobileChatTopInset}px)` } as CSSProperties)
      : undefined
  const requestedTab = requestedWorkspaceTab(payload, location.search)

  useLayoutEffect(() => {
    const linkedTab = requestedWorkspaceTab(payload, window.location.search) || linkedWorkspaceTab(payload, window.location.hash)
    const nextPanelState = linkedTab ? { collapsed: false, persistInitialState: false } : initialWorkspacePanelState(payload)
    skipInitialPanelPersistenceRef.current = !nextPanelState.persistInitialState
    setPanelCollapsed(nextPanelState.collapsed)
    setActiveTab(linkedTab || storedWorkspaceTab() || defaultWorkspaceTab(payload))
    setActiveMobileTab(linkedTab || "chat")
    setBookmarkTarget(null)
    setBookmarkPickerOpen(false)
    setChatFindOpen(false)
    revealHeader()
  }, [payload.chat.id, revealHeader])

  useEffect(() => {
    const match = window.location.hash.match(/^#(walkthrough-\d+)$/)
    if (!match || initialLinkedTab === null) return
    if (isDesktop ? panelCollapsed : showMobileChatColumn) return

    const frame = window.requestAnimationFrame(() => document.getElementById(match[1])?.scrollIntoView({ block: "nearest" }))
    return () => window.cancelAnimationFrame(frame)
  }, [initialLinkedTab, isDesktop, panelCollapsed, showMobileChatColumn])

  useEffect(() => {
    // Only repair a selection that vanished; a null selection stays null so a newly appearing tab is badged, not auto-selected.
    if (activeTab !== null && !availableTabs.includes(activeTab)) setActiveTab(defaultWorkspaceTab(payload))
    if (activeMobileTab !== "chat" && !availableTabs.includes(activeMobileTab)) setActiveMobileTab("chat")
  }, [activeMobileTab, activeTab, availableTabs, payload])

  useEffect(() => {
    if (requestedTab === null || !availableTabs.includes(requestedTab)) return

    setPanelCollapsed(false)
    setActiveTab(requestedTab)
    setActiveMobileTab(requestedTab)
    setActiveFindSurface("workspace")
  }, [availableTabs, payload.chat.id, requestedTab])

  useEffect(() => {
    if (!showMobileWorkspaceTabs && activeMobileTab !== "chat") setActiveMobileTab("chat")
  }, [activeMobileTab, showMobileWorkspaceTabs])

  useEffect(() => {
    if (isDesktop) return
    if (showMobileWorkspaceTabs && activeMobileTab === "chat") return

    revealHeader()
  }, [activeMobileTab, isDesktop, revealHeader, showMobileWorkspaceTabs])

  useEffect(() => {
    if (activeTab !== null) storeWorkspacePreference(CHAT_WORKSPACE_TAB_KEY, activeTab)
  }, [activeTab])

  useEffect(() => {
    storeWorkspacePreference(CHAT_WORKSPACE_WIDTH_KEY, String(workspaceWidth))
  }, [workspaceWidth])

  useEffect(() => {
    if (skipInitialPanelPersistenceRef.current) {
      skipInitialPanelPersistenceRef.current = false
      return
    }

    storeWorkspacePreference(CHAT_WORKSPACE_COLLAPSED_KEY, String(panelCollapsed))
  }, [panelCollapsed])

  function beginResize(event: ReactMouseEvent<HTMLButtonElement>) {
    event.preventDefault()
    const startX = event.clientX
    const startWidth = workspaceWidth

    function resize(moveEvent: MouseEvent) {
      setWorkspaceWidth(clampWorkspaceWidth(startWidth - (moveEvent.clientX - startX)))
    }

    function stopResize() {
      window.removeEventListener("mousemove", resize)
      window.removeEventListener("mouseup", stopResize)
    }

    window.addEventListener("mousemove", resize)
    window.addEventListener("mouseup", stopResize)
  }

  function selectTab(tab: WorkspaceTab | null) {
    setActiveTab(tab)
  }

  function selectMobileTab(tab: MobileChatTab) {
    setActiveMobileTab(tab)
    setActiveFindSurface(tab === "chat" ? "chat" : "workspace")
    if (tab === "chat") return

    selectTab(tab)
  }

  function openPinnedMessages() {
    setPanelCollapsed(false)
    setActiveMobileTab("pinned")
    setActiveFindSurface("workspace")
    selectTab("pinned")
  }

  // Confirming a Job/Epic proposal reveals the Jobs tab and badges it; it never selects it.
  const handleJobsConfirmed = useCallback((count: number) => notifyTabAttention({ tab: "jobs", count }), [notifyTabAttention])

  function selectBookmark(messageId: number) {
    setActiveMobileTab("chat")
    setActiveFindSurface("chat")
    bookmarkRequestIdRef.current += 1
    setBookmarkTarget({ messageId, requestId: bookmarkRequestIdRef.current })
  }

  const openContextFind = useCallback(() => {
    const surface = contextFindSurface({ activeSurface: activeFindSurface, isDesktop, panelCollapsed, showMobileChatColumn })
    if (surface === "workspace") {
      if (activeTab === "files") return filesFindOpenerRef.current?.() ?? false
      return false
    }

    return chatFindOpenerRef.current?.() ?? false
  }, [activeFindSurface, activeTab, isDesktop, panelCollapsed, showMobileChatColumn])

  useContextFindShortcut({ onOpen: openContextFind })

  useChatActions({
    payload,
    tabs: availableTabs,
    open(tab) {
      setPanelCollapsed(false)
      selectMobileTab(tab)
    },
    bookmarks: () => setBookmarkPickerOpen(true),
    find() {
      selectMobileTab("chat")
      if (!chatFindOpenerRef.current) requestAnimationFrame(() => chatFindOpenerRef.current?.())
      else chatFindOpenerRef.current()
    },
    refresh(key, path) {
      refreshRecentChats(actionClient)
      if (path) navigate(withRoutePrefix(path, prefix))
      else if (["hide", "destroy", "mark_unread"].includes(key)) navigate(withRoutePrefix("/chats/search", prefix))
      else {
        if (key === "clear_messages") actionClient.setQueryData(queryKey, { ...payload, messages: [], has_more_older: false })
        void actionClient.invalidateQueries({ queryKey })
        void actionClient.invalidateQueries({ queryKey: ["chat-shares", payload.chat.id] })
        void actionClient.invalidateQueries({ queryKey: ["chat-share-candidates", payload.chat.id] })
      }
    }
  })

  const commandHandlers: ChatSystemCommandHandlers = {
    openBookmarks: () => {
      setBookmarkPickerOpen(true)
    },
    openSettings: () => onSettingsOpenChange(true)
  }

  if (!isDesktop) {
    return (
      <div
        className="relative flex min-h-0 flex-1 flex-col bg-white dark:bg-gray-950"
        data-testid="mobile-chat-route-shell"
        style={
          {
            "--mobile-chat-stream-top-breathing-room": `calc(var(--mobile-chat-app-header-height,0px) + ${mobileChatTopInset}px + 0.75rem)`
          } as CSSProperties
        }
      >
        <MobileChatTopChrome
          activeMobileTab={activeMobileTab}
          attention={tabAttention}
          availableTabs={availableTabs}
          autoHideActive={mobileTabsAutoHideActive}
          payload={payload}
          showMobileWorkspaceTabs={showMobileWorkspaceTabs}
          usageOverlayHidden={chatFindOpen}
          onSelectMobileTab={selectMobileTab}
        />
        <div className="flex min-h-0 w-full flex-1" data-testid="mobile-chat-surface">
          {showMobileChatColumn ? (
            <ChatColumn
              bookmarkTarget={bookmarkTarget}
              chatId={chatId}
              commandHandlers={commandHandlers}
              contextFindOpenerRef={chatFindOpenerRef}
              payload={payload}
              prefix={prefix}
              queryKey={queryKey}
              showUsageOverlay={false}
              onFindOpenChange={setChatFindOpen}
              onNotice={onNotice}
              onOpenPinnedMessages={openPinnedMessages}
              onSelectMessage={selectBookmark}
              onSelectWorkspaceTab={handleJobsConfirmed}
              onSurfaceActive={() => setActiveFindSurface("chat")}
            />
          ) : (
            <div className="min-h-0 flex-1 overflow-hidden" data-testid="mobile-workspace-panel-shell" style={mobileWorkspacePanelStyle}>
              <Suspense fallback={<PanelMessage>{t("loading_chat")}</PanelMessage>}>
                <ChatWorkspacePanel
                  activeTab={activeTab}
                  attention={tabAttention}
                  showTabs={false}
                  onSelectTab={selectTab}
                  payload={payload}
                  queryKey={queryKey}
                  onNotice={onNotice}
                  onBookmarkSelect={selectBookmark}
                  contextFindOpenerRef={filesFindOpenerRef}
                  onSurfaceActive={() => setActiveFindSurface("workspace")}
                />
              </Suspense>
            </div>
          )}
        </div>
        {settingsOpen ? (
          <Suspense fallback={null}>
            <ChatSettingsDialog payload={payload} prefix={prefix} queryKey={queryKey} onClose={() => onSettingsOpenChange(false)} />
          </Suspense>
        ) : null}
        {bookmarkPickerOpen ? (
          <BookmarkPickerModal payload={payload} queryKey={queryKey} onClose={() => setBookmarkPickerOpen(false)} onSelect={selectBookmark} />
        ) : null}
      </div>
    )
  }

  return (
    <div
      className="relative flex min-h-0 flex-1 flex-col gap-4 lg:grid lg:gap-0"
      style={{
        gridTemplateColumns: panelCollapsed ? "minmax(0,1fr) 0 2.5rem" : `minmax(0,1fr) 0.25rem minmax(${CHAT_WORKSPACE_MIN_WIDTH}px,${workspaceWidth}px)`,
        transition: "grid-template-columns 150ms ease"
      }}
    >
      <ChatColumn
        bookmarkTarget={bookmarkTarget}
        chatId={chatId}
        commandHandlers={commandHandlers}
        contextFindOpenerRef={chatFindOpenerRef}
        payload={payload}
        prefix={prefix}
        queryKey={queryKey}
        showUsageOverlay
        onFindOpenChange={setChatFindOpen}
        onNotice={onNotice}
        onOpenPinnedMessages={openPinnedMessages}
        onSelectMessage={selectBookmark}
        onSelectWorkspaceTab={handleJobsConfirmed}
        onSurfaceActive={() => setActiveFindSurface("chat")}
      />
      {panelCollapsed ? null : (
        <button
          aria-label={t("resize_workspace")}
          className="hidden cursor-col-resize rounded-sm bg-transparent transition hover:bg-brand/20 focus:bg-brand/20 focus:outline-none lg:block"
          onMouseDown={beginResize}
          type="button"
        />
      )}
      {panelCollapsed ? (
        <div className="pointer-events-none absolute right-0 top-3 hidden w-10 lg:flex lg:justify-start">
          <button
            aria-label={t("open_workspace")}
            className="pointer-events-auto relative rounded p-1.5 text-gray-400 transition hover:bg-gray-100 hover:text-gray-700 dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
            onClick={() => setPanelCollapsed(false)}
            title={t("open_panel")}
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
              <polyline points="12 9 15 12 12 15" />
            </svg>
            {hasTabAttention(tabAttention) ? (
              <span className="absolute right-0.5 top-0.5" data-testid="workspace-open-attention">
                <span aria-hidden="true" className="block h-2 w-2 rounded-full bg-danger" />
                <span className="sr-only">{t("workspace_new_activity")}</span>
              </span>
            ) : null}
          </button>
        </div>
      ) : null}
      {!panelCollapsed ? (
        <Suspense fallback={<PanelMessage>{t("loading_chat")}</PanelMessage>}>
          <ChatWorkspacePanel
            activeTab={activeTab}
            attention={tabAttention}
            onSelectTab={selectTab}
            onToggleCollapse={() => setPanelCollapsed(true)}
            payload={payload}
            queryKey={queryKey}
            onNotice={onNotice}
            onBookmarkSelect={selectBookmark}
            contextFindOpenerRef={filesFindOpenerRef}
            onSurfaceActive={() => setActiveFindSurface("workspace")}
          />
        </Suspense>
      ) : null}
      {settingsOpen ? (
        <Suspense fallback={null}>
          <ChatSettingsDialog payload={payload} prefix={prefix} queryKey={queryKey} onClose={() => onSettingsOpenChange(false)} />
        </Suspense>
      ) : null}
      {bookmarkPickerOpen ? (
        <BookmarkPickerModal payload={payload} queryKey={queryKey} onClose={() => setBookmarkPickerOpen(false)} onSelect={selectBookmark} />
      ) : null}
    </div>
  )
}

function MobileChatTopChrome({
  activeMobileTab,
  attention,
  availableTabs,
  autoHideActive,
  payload,
  showMobileWorkspaceTabs,
  usageOverlayHidden,
  onSelectMobileTab
}: {
  activeMobileTab: MobileChatTab
  attention: TabAttentionMap
  availableTabs: WorkspaceTab[]
  autoHideActive: boolean
  payload: ChatPayload
  showMobileWorkspaceTabs: boolean
  usageOverlayHidden: boolean
  onSelectMobileTab: (tab: MobileChatTab) => void
}) {
  const { t } = useT("chat")
  const { hidden, offset, setContentHeight } = useMobileChatHeaderControls()
  const topChromeRef = useRef<HTMLDivElement | null>(null)

  useLayoutEffect(() => {
    if (!showMobileWorkspaceTabs) {
      setContentHeight(0)
      return
    }

    const node = topChromeRef.current
    if (!node) return

    const reportHeight = () => {
      const measured = node.getBoundingClientRect().height
      setContentHeight(measured > 0 ? measured : MOBILE_CHAT_TOP_CHROME_FALLBACK_HEIGHT)
    }
    reportHeight()
    if (typeof ResizeObserver === "undefined") return

    const observer = new ResizeObserver(reportHeight)
    observer.observe(node)
    return () => observer.disconnect()
  }, [setContentHeight, showMobileWorkspaceTabs])

  if (!showMobileWorkspaceTabs) return null

  return (
    <div
      className={`absolute inset-x-0 top-[var(--mobile-chat-app-header-height,0px)] z-10 border-b border-gray-200 dark:border-gray-700 ${MOBILE_CHROME_SURFACE_CLASS} ${MOBILE_CHROME_TOP_OVERLAP_CLASS} ${autoHideActive ? "transition-[transform,opacity] duration-150 ease-out" : ""}`}
      data-testid="mobile-chat-tabs-shell"
      ref={topChromeRef}
      style={
        autoHideActive
          ? {
              opacity: hidden ? 0 : 1,
              transform: `translateY(-${offset}px)`
            }
          : undefined
      }
    >
      <UnderlineTabs
        activeKey={activeMobileTab}
        ariaLabel={t("aria_mobile_tabs")}
        className="flex min-h-[44px] overflow-x-auto px-[max(0.5rem,env(safe-area-inset-left))] pt-2 text-sm font-medium"
        itemClassName="max-w-[33vw] truncate px-3 py-2"
        items={(["chat", ...availableTabs] as MobileChatTab[]).map((tab) => ({
          key: tab,
          label: mobileChatTabLabel(tab, t, payload.preview_panels, payload.workspace_tabs),
          badge: tab === "chat" ? undefined : workspaceTabBadge(attention[tab], t)
        }))}
        onSelect={onSelectMobileTab}
      />
      {activeMobileTab === "chat" && !usageOverlayHidden ? <UsageOverlay mobile payload={payload} /> : null}
    </div>
  )
}

function BookmarkPickerModal({
  payload,
  queryKey,
  onClose,
  onSelect
}: {
  payload: ChatPayload
  queryKey: ChatQueryKey
  onClose: () => void
  onSelect: (messageId: number) => void
}) {
  const { t } = useT("chat")
  const bookmarksQuery = useChatBookmarks(payload.chat.id, queryKey[2])
  const bookmarks = bookmarksQuery.data?.bookmarks ?? []

  function selectBookmark(bookmark: ChatBookmark) {
    onSelect(bookmark.anchor_message_id ?? bookmark.chat_message_id)
    onClose()
  }

  return (
    <div className="fixed inset-0 z-40 flex items-center justify-center bg-gray-950/35 p-4" onClick={onClose} role="presentation">
      <section
        aria-labelledby="bookmark-picker-title"
        aria-modal="true"
        className="w-full max-w-md rounded border border-gray-200 bg-white shadow-xl dark:border-gray-700 dark:bg-gray-900"
        onClick={(event) => event.stopPropagation()}
        role="dialog"
      >
        <header className="flex items-center justify-between border-b border-gray-200 px-4 py-3 dark:border-gray-700">
          <SectionHeading id="bookmark-picker-title">{t("bookmarks")}</SectionHeading>
          <button
            aria-label={t("close_bookmarks")}
            className="rounded p-1 text-gray-500 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-200"
            onClick={onClose}
            type="button"
          >
            <CloseIcon className="h-4 w-4" />
          </button>
        </header>
        <div className="max-h-[min(24rem,calc(100dvh-10rem))] overflow-y-auto p-2">
          {bookmarksQuery.isPending ? (
            <div className="px-2 py-6 text-center text-sm text-gray-500 dark:text-gray-400">{t("loading_bookmarks")}</div>
          ) : bookmarks.length === 0 ? (
            <div className="px-2 py-6 text-center text-sm text-gray-500 dark:text-gray-400">{t("no_bookmarks")}</div>
          ) : (
            <div className="space-y-1">
              {bookmarks.map((bookmark) => (
                <button
                  className="flex w-full items-center gap-3 rounded px-3 py-2 text-left text-sm text-gray-800 hover:bg-gray-50 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-100 dark:hover:bg-gray-800"
                  key={bookmark.id}
                  onClick={() => selectBookmark(bookmark)}
                  type="button"
                >
                  <span aria-hidden="true" className="h-1.5 w-1.5 shrink-0 rounded-full bg-gray-400 dark:bg-gray-500" />
                  <span className="min-w-0 break-words">{bookmark.label}</span>
                </button>
              ))}
            </div>
          )}
        </div>
      </section>
    </div>
  )
}

function AttachedCodingJobStrip({ payload, queryKey, onNotice }: { payload: ChatPayload; queryKey: ChatQueryKey; onNotice: (message: string | null) => void }) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const cancelPath = payload.paths.app_cancel_coding_checkout_path
  const submitPath = payload.paths.app_create_coding_handoff_path
  const attachedJob = payload.attached_coding_job
  const submit = useMutation({
    mutationFn: () => createCodingHandoff(submitPath!),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      onNotice(t("attached_job_submit_notice"))
    },
    onError: (error) => {
      onNotice(errorMessage(error, t("attached_job_submit_error")))
    }
  })
  const cancel = useMutation({
    mutationFn: () => cancelCodingCheckout(cancelPath!),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      onNotice(t("attached_job_detached_notice"))
    },
    onError: (error) => {
      onNotice(errorMessage(error, t("attached_job_detach_error")))
    }
  })

  if (!payload.coding_mode_enabled || !attachedJob) return null

  const submitDisabled = !attachedJob.can_submit || !submitPath || submit.isPending || cancel.isPending
  const cancelDisabled = !attachedJob.can_cancel || !cancelPath || submit.isPending || cancel.isPending

  return (
    <div
      className="flex flex-wrap items-center justify-between gap-3 rounded border border-gray-200 bg-white px-3 py-2 text-sm text-gray-700 shadow-sm dark:border-gray-700 dark:bg-gray-900 dark:text-gray-200"
      data-testid="attached-coding-job-strip"
    >
      <div className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
        <span aria-hidden="true" className={`h-2 w-2 rounded-full ${attachedJob.checkout_uncommitted ? "bg-amber-500" : "bg-emerald-500"}`} />
        <span className="font-medium text-gray-900 dark:text-gray-100">{t("attached_job_label")}</span>
        <SlugHoverCard id={attachedJob.id} kind="job">
          <CopyableSlug className="text-xs normal-case" slug={attachedJob.slug} />
        </SlugHoverCard>
        <span className="min-w-0 max-w-[28rem] truncate text-gray-600 dark:text-gray-300">{attachedJob.title}</span>
        {attachedJob.checkout_uncommitted ? (
          <span className="text-xs font-medium text-amber-700 dark:text-amber-300">{t("attached_job_uncommitted")}</span>
        ) : null}
      </div>
      <div className="flex shrink-0 items-center gap-2">
        <Button
          disabled={submitDisabled}
          onClick={() => submit.mutate()}
          size="sm"
          title={attachedJob.checkout_uncommitted ? t("attached_job_submit_dirty_title") : t("attached_job_submit")}
          type="button"
          variant="secondary"
        >
          {submit.isPending ? t("attached_job_submitting") : t("attached_job_submit")}
        </Button>
        <Button disabled={cancelDisabled} onClick={() => cancel.mutate()} size="sm" type="button" variant="secondary">
          {cancel.isPending ? t("attached_job_detaching") : t("attached_job_detach")}
        </Button>
      </div>
    </div>
  )
}

export function ChatTour() {
  const { run, handleJoyrideCallback } = useTour("chat")
  const { t } = useT("tours")

  const steps: Step[] = [
    {
      target: '[data-tour="chat-compose"]',
      title: t("chat.step_compose_title"),
      content: t("chat.step_compose_content"),
      placement: "top"
    },
    {
      target: '[data-tour="chat-message-list-top"]',
      title: t("chat.step_messages_title"),
      content: t("chat.step_messages_content"),
      placement: "bottom"
    },
    {
      target: '[data-tour="chat-compose"]',
      title: t("chat.step_slash_title"),
      content: t("chat.step_slash_content"),
      placement: "top"
    }
  ]

  return <SyrusTour steps={steps} run={run} onEvent={(data) => handleJoyrideCallback(data)} />
}

function ChatAgentRoster({ payload, queryKey, onNotice }: { payload: ChatPayload; queryKey: ChatQueryKey; onNotice: (message: string | null) => void }) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const removal = useMutation({
    mutationFn: (coworkerId: number) => removeChatAgent(payload.chat.id, coworkerId),
    onSuccess: (_result, coworkerId) => {
      queryClient.setQueryData(queryKey, (current: ChatPayload | undefined) =>
        current
          ? {
              ...current,
              agent_roster: (current.agent_roster || []).filter((agent) => agent.id !== coworkerId)
            }
          : current
      )
      void queryClient.invalidateQueries({ queryKey: ["chat-mentionables", payload.chat.id] })
    },
    onError: (error) => onNotice(errorMessage(error, t("command_failed")))
  })
  const updatePolicy = useMutation({
    mutationFn: ({ coworkerId, afterReply }: { coworkerId: number; afterReply: "wake" | "quiet" }) => updateChatAgent(payload.chat.id, coworkerId, afterReply),
    onSuccess: ({ agent }) => {
      queryClient.setQueryData(queryKey, (current: ChatPayload | undefined) =>
        current ? { ...current, agent_roster: (current.agent_roster || []).map((item) => (item.id === agent.id ? agent : item)) } : current
      )
    },
    onError: (error) => onNotice(errorMessage(error, t("command_failed")))
  })
  const roster = payload.agent_roster || []
  if (roster.length === 0) return null

  return (
    <div aria-label={t("agent_roster")} className="mt-2 flex flex-wrap items-center gap-1.5">
      {roster.map((agent) => (
        <span
          className="inline-flex items-center gap-1.5 rounded-full border border-border bg-surface-subtle py-1 pl-1 pr-2 text-xs text-text-secondary"
          key={agent.id}
        >
          <Avatar avatarKey={agent.avatar_key} avatarUrl={agent.avatar_url} accentHex={agent.accent_hex} name={agent.name} size="xs" />
          <span className="min-w-[4rem] max-w-[10rem] shrink-0 truncate" title={`${agent.name} (@${agent.handle})`}>
            {agent.name} <span className="text-text-muted">@{agent.handle}</span>
          </span>
          {agent.removable ? (
            <Select
              aria-label={t("after_reply_for", { name: agent.name })}
              className="rounded border border-border bg-surface px-1 py-0.5 text-xs"
              disabled={updatePolicy.isPending}
              onChange={(event) => updatePolicy.mutate({ coworkerId: agent.id, afterReply: event.target.value as "wake" | "quiet" })}
              value={agent.after_reply}
            >
              <option value="wake">{t("after_reply_wake")}</option>
              <option value="quiet">{t("after_reply_quiet")}</option>
            </Select>
          ) : null}
          {agent.removable ? (
            <button
              aria-label={t("remove_agent", { name: agent.name })}
              className="rounded-full p-0.5 text-text-muted hover:bg-surface-raised hover:text-text-primary disabled:opacity-50"
              disabled={removal.isPending}
              onClick={() => removal.mutate(agent.id)}
              type="button"
            >
              <CloseIcon className="h-3 w-3" />
            </button>
          ) : null}
        </span>
      ))}
    </div>
  )
}

function ChatColumn({
  bookmarkTarget,
  chatId,
  commandHandlers,
  contextFindOpenerRef,
  payload,
  prefix,
  queryKey,
  showUsageOverlay,
  onFindOpenChange,
  onNotice,
  onOpenPinnedMessages,
  onSelectMessage,
  onSelectWorkspaceTab,
  onSurfaceActive
}: {
  bookmarkTarget: BookmarkTarget | null
  chatId: string
  commandHandlers: ChatSystemCommandHandlers
  contextFindOpenerRef?: MutableRefObject<ContextFindOpener | null>
  payload: ChatPayload
  prefix: string
  queryKey: ChatQueryKey
  showUsageOverlay: boolean
  onFindOpenChange?: (open: boolean) => void
  onNotice: (message: string | null) => void
  onOpenPinnedMessages: () => void
  onSelectMessage: (messageId: number) => void
  onSelectWorkspaceTab: (confirmedJobCount: number) => void
  onSurfaceActive: () => void
}) {
  const [hasSentFirstMessage, setHasSentFirstMessage] = useState(false)
  const olderMessageRequesterRef = useRef<OlderMessageRequester | null>(null)
  const [canLoadEarlierMessages, setCanLoadEarlierMessages] = useState(payload.has_more_older)
  const [contextFindOpen, setContextFindOpen] = useState(false)
  const [shareDialogOpen, setShareDialogOpen] = useState(false)
  // Reported by Compose's own ResizeObserver on its floating form element —
  // exposed as a CSS variable so the message stream's bottom padding and the
  // "new messages" pill (both siblings, not descendants, of Compose) can
  // track the composer's actual rendered height instead of a static guess.
  const [composerHeight, setComposerHeight] = useState<number | null>(null)
  const { t } = useT("chat")
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)
  const activeGoal = currentChatGoal(payload)
  const landing = payload.messages.length === 0 && !hasSentFirstMessage && !activeGoal
  const title = chatDisplayTitle(payload.chat)
  const showsLocalConnection = payload.local_mode_enabled && payload.chat.mode === "local" && payload.chat.local_daemon_state === "connected"
  const mobileGap = payload.chat.mode === "planning" && !activeGoal && !showsLocalConnection ? "gap-1 sm:gap-4" : "gap-1 sm:gap-2"
  const columnLayout = landing ? "items-center justify-center gap-6 px-4" : isDesktop ? "chat-column gap-2" : mobileGap

  useEffect(() => {
    setHasSentFirstMessage(false)
    setCanLoadEarlierMessages(payload.has_more_older)
  }, [payload.chat.id, payload.has_more_older])

  useEffect(() => {
    setContextFindOpen(false)
  }, [payload.chat.id])

  const handleFindOpenChange = useCallback(
    (open: boolean) => {
      setContextFindOpen(open)
      onFindOpenChange?.(open)
    },
    [onFindOpenChange]
  )

  // Deliberately scoped to chat.id alone (not has_more_older, which this
  // same effect above tracks too): has_more_older can flip mid-session
  // (e.g. after "Load earlier messages") with no composer resize alongside
  // it, so resetting composerHeight on that dep would wipe the tracked
  // height with nothing left to re-measure it — reintroducing the covered
  // history bug this state exists to fix. A real chat switch remounts
  // Compose (key={chatId}), whose own effect re-measures immediately.
  useEffect(() => {
    setComposerHeight(null)
  }, [payload.chat.id])

  const loadEarlierMessagesFromCompose = useCallback(() => olderMessageRequesterRef.current?.({ preserveScroll: false }) ?? false, [])

  return (
    <section
      className={`relative flex min-h-0 min-w-0 flex-1 flex-col transition-all duration-500 ${columnLayout}`}
      onFocusCapture={onSurfaceActive}
      onPointerDownCapture={onSurfaceActive}
      style={composerHeight != null ? ({ "--chat-composer-height": `${composerHeight}px` } as CSSProperties) : undefined}
    >
      <ChatTour />
      <ChatShareDialog chatId={payload.chat.id} open={shareDialogOpen} onClose={() => setShareDialogOpen(false)} />
      {!landing && isDesktop ? (
        <header className="chat-title-row -ml-2 flex min-w-0 items-center gap-2 border-b border-gray-200 pl-3 xl:-mr-1 xl:pr-1 dark:border-gray-700">
          <button
            aria-label={t("chat_settings")}
            className="shrink-0 rounded p-1.5 text-gray-400 transition hover:bg-gray-100 hover:text-gray-700 dark:text-gray-500 dark:hover:bg-gray-800 dark:hover:text-gray-300"
            onClick={commandHandlers.openSettings}
            title={t("chat_settings")}
            type="button"
          >
            <GearIcon className="h-5 w-5" />
          </button>
          {payload.chat.current_user_id === payload.chat.user_id ? (
            <button
              className="shrink-0 rounded px-2 py-1 text-sm text-text-secondary hover:bg-surface-raised"
              onClick={() => setShareDialogOpen(true)}
              type="button"
            >
              {t("share_people")}
            </button>
          ) : null}
          <div className="min-w-0 flex-1">
            <h1
              className={`flex min-w-0 items-center gap-2 text-3xl font-semibold ${payload.chat.title_pending ? "animate-pulse text-gray-400 dark:text-gray-500" : "text-gray-900 dark:text-gray-100"}`}
            >
              <span className="min-w-0 flex-1 truncate" title={title}>
                {title}
              </span>
              <ProviderAvailabilityWarning availability={payload.chat.provider_availability} className="mt-1" />
            </h1>
          </div>
        </header>
      ) : null}
      {payload.chat.read_only ? (
        <div
          className="mx-2 mt-2 flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1 rounded-[var(--radius-control)] border border-border bg-surface-raised px-3 py-2 text-sm text-text-secondary sm:mx-0 sm:mt-0"
          role="note"
        >
          <span className="font-semibold text-text-primary lg:hidden">{title}</span>
          <span className="font-medium text-text-primary">{t("shared_chat_read_only_label")}</span>
          <span>{t("shared_chat_read_only_description")}</span>
        </div>
      ) : null}
      {!landing && isDesktop ? (
        <>
          {showsLocalConnection ? (
            <div className="mt-1 flex items-center gap-1.5 text-sm text-emerald-700 dark:text-emerald-400">
              <span aria-hidden="true" className="h-2 w-2 rounded-full bg-emerald-500" />
              <span>{t("local_daemon_connected", { repo: payload.chat.local_daemon_repo ?? "", branch: payload.chat.local_daemon_branch ?? "" })}</span>
            </div>
          ) : null}
          {payload.chat.opened_by_coworker ? (
            <div className="mt-1 text-sm text-text-secondary">{t("opened_by_coworker", { handle: payload.chat.opened_by_coworker.handle })}</div>
          ) : null}
          {payload.chat.conversation_kind === "group" ? (
            <GroupChatParticipants payload={payload} prefix={prefix} queryKey={queryKey} onNotice={onNotice} />
          ) : null}
          <ChatAgentRoster payload={payload} queryKey={queryKey} onNotice={onNotice} />
        </>
      ) : null}
      {!landing && !isDesktop && (payload.agent_roster?.length ?? 0) > 0 ? (
        <section
          className="mx-2 mt-[var(--mobile-chrome-visible-top-inset,0px)] shrink-0 rounded-lg border border-border bg-surface px-3 py-2"
          data-testid="mobile-chat-agent-roster"
        >
          <h2 className="text-xs font-medium text-text-muted">{t("agent_roster")}</h2>
          <ChatAgentRoster payload={payload} queryKey={queryKey} onNotice={onNotice} />
        </section>
      ) : null}
      {landing ? (
        <h1 className="text-center text-3xl font-semibold tracking-normal text-gray-950 sm:text-4xl dark:text-gray-100">{t("landing_prompt")}</h1>
      ) : null}
      {activeGoal ? <ActiveGoalStrip goal={activeGoal} payload={payload} queryKey={queryKey} onNotice={onNotice} /> : null}
      {payload.local_mode_enabled && payload.chat.mode === "local" ? <LocalDaemonBanner payload={payload} /> : null}
      {!landing ? <PinnedMessagesBar payload={payload} queryKey={queryKey} onSelectMessage={onSelectMessage} onViewAll={onOpenPinnedMessages} /> : null}
      {!landing ? <AttachedCodingJobStrip payload={payload} queryKey={queryKey} onNotice={onNotice} /> : null}
      <div
        className={`chat-message-list relative min-h-0 overflow-hidden rounded-none border-0 border-gray-200 bg-white transition-all duration-500 ease-out dark:border-gray-700 dark:bg-gray-950 ${landing ? "xl:rounded-t xl:border xl:border-b-0 h-0 w-full max-w-2xl opacity-0" : "flex-1 opacity-100 xl:border-x"}`}
        data-tour="chat-message-list"
      >
        <div data-tour="chat-message-list-top" className="absolute inset-x-0 top-0 h-0" />
        <MessageStream
          bookmarkTarget={bookmarkTarget}
          contextFindOpenerRef={contextFindOpenerRef}
          olderMessageRequesterRef={olderMessageRequesterRef}
          payload={payload}
          prefix={prefix}
          queryKey={queryKey}
          onCanLoadOlderChange={setCanLoadEarlierMessages}
          onFindOpenChange={handleFindOpenChange}
          onNotice={onNotice}
          onSelectWorkspaceTab={onSelectWorkspaceTab}
        />
        {showUsageOverlay && !contextFindOpen ? <UsageOverlay payload={payload} /> : null}
        {!landing && !payload.chat.read_only ? (
          <Compose
            key={chatId}
            canLoadEarlierMessages={canLoadEarlierMessages}
            chatId={chatId}
            commandHandlers={commandHandlers}
            onComposerHeightChange={setComposerHeight}
            onLoadEarlierMessages={loadEarlierMessagesFromCompose}
            payload={payload}
            prefix={prefix}
            queryKey={queryKey}
            onNotice={onNotice}
            onMessageSent={() => setHasSentFirstMessage(true)}
          />
        ) : null}
      </div>
      {landing && !payload.chat.read_only ? (
        <div className="w-full max-w-sm sm:max-w-2xl">
          <Compose
            key={chatId}
            autoFocus
            canLoadEarlierMessages={canLoadEarlierMessages}
            chatId={chatId}
            commandHandlers={commandHandlers}
            floating={false}
            hideScratchpadControls
            onComposerHeightChange={setComposerHeight}
            onLoadEarlierMessages={loadEarlierMessagesFromCompose}
            payload={payload}
            prefix={prefix}
            queryKey={queryKey}
            onNotice={onNotice}
            onMessageSent={() => setHasSentFirstMessage(true)}
          />
        </div>
      ) : null}
    </section>
  )
}

function currentChatGoal(payload: ChatPayload) {
  return payload.active_goal ?? payload.chat.active_goal ?? null
}

function ActiveGoalStrip({
  goal,
  payload,
  queryKey,
  onNotice
}: {
  goal: ChatGoal
  payload: ChatPayload
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [editOpen, setEditOpen] = useState(false)
  const [goalTextExpanded, setGoalTextExpanded] = useState(false)
  const agentActive = isAgentActive(payload)
  const busyTitle = agentActive ? t("goal_controls_disabled_agent_active") : undefined
  const disabled = agentActive
  const canMutateGoal = goal.status === "active" || goal.status === "paused"
  const mutateGoal = useMutation({
    mutationFn: (action: "pause" | "resume" | "stop") => {
      if (action === "pause") return pauseChatGoal(payload.chat.id)
      if (action === "resume") return resumeChatGoal(payload.chat.id)
      return stopChatGoal(payload.chat.id)
    },
    onSuccess: (updated, action) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, updated.chat)
      onNotice(goalActionNotice(action, t))
    },
    onError: (error) => onNotice(errorMessage(error, t("goal_update_error")))
  })
  const effectiveMode = goalMode(goal, payload)
  const statusLabel = goalStatusLabel(goal.status, t)
  const policyLabel = goalPolicyLabel(goal, effectiveMode, t)
  const goalTextId = `active-goal-text-${goal.id}`

  return (
    <section
      className="flex w-full flex-col gap-3 rounded border border-info/30 bg-info/5 px-3 py-2.5 text-sm text-gray-800 dark:border-info/40 dark:bg-gray-900 dark:text-gray-100"
      data-testid="active-goal-strip"
    >
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0 flex-1">
          <div className="flex flex-wrap items-center gap-2">
            <span
              className={`h-2 w-2 rounded-full ${goal.status === "active" ? "bg-emerald-500" : goal.status === "paused" ? "bg-amber-500" : goal.status === "blocked" ? "bg-red-500" : "bg-gray-400"}`}
              aria-hidden="true"
            />
            <span className="font-semibold">{t("goal_heading")}</span>
            <span className="rounded border border-gray-200 bg-white px-2 py-0.5 text-xs font-medium text-gray-700 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-300">
              {statusLabel}
            </span>
            <span className="text-xs text-gray-500 dark:text-gray-400">{policyLabel}</span>
          </div>
        </div>
        <div className="flex shrink-0 items-center gap-1">
          <GoalIconButton
            ariaControls={goalTextId}
            ariaExpanded={goalTextExpanded}
            disabled={false}
            label={goalTextExpanded ? t("goal_collapse") : t("goal_expand")}
            title={goalTextExpanded ? t("goal_collapse") : t("goal_expand")}
            onClick={() => setGoalTextExpanded((value) => !value)}
          >
            <ChevronIcon className={`h-4 w-4 transition-transform ${goalTextExpanded ? "rotate-90" : ""}`} />
          </GoalIconButton>
          <GoalIconButton
            disabled={disabled || mutateGoal.isPending || !canMutateGoal}
            label={t("goal_edit")}
            title={busyTitle || t("goal_edit")}
            onClick={() => setEditOpen(true)}
          >
            <PencilIcon className="h-4 w-4" />
          </GoalIconButton>
          {goal.status === "paused" ? (
            <GoalIconButton
              disabled={disabled || mutateGoal.isPending}
              label={t("goal_resume")}
              title={busyTitle || t("goal_resume")}
              onClick={() => mutateGoal.mutate("resume")}
            >
              <PlayIcon />
            </GoalIconButton>
          ) : (
            <GoalIconButton
              disabled={disabled || mutateGoal.isPending || goal.status !== "active"}
              label={t("goal_pause")}
              title={busyTitle || t("goal_pause")}
              onClick={() => mutateGoal.mutate("pause")}
            >
              <PauseIcon />
            </GoalIconButton>
          )}
          <GoalIconButton
            disabled={disabled || mutateGoal.isPending || !canMutateGoal}
            label={t("goal_stop")}
            title={busyTitle || t("goal_stop")}
            onClick={() => mutateGoal.mutate("stop")}
          >
            <StopIcon />
          </GoalIconButton>
        </div>
      </div>
      <div
        id={goalTextId}
        className={`min-w-0 break-words text-gray-900 dark:text-gray-100 ${goalTextExpanded ? "max-h-[25vh] overflow-y-auto pr-1" : "line-clamp-1 overflow-hidden"}`}
        data-testid="active-goal-text"
      >
        <p className="whitespace-pre-wrap">{goal.prompt}</p>
        {goal.completion_condition ? (
          <p className="mt-0.5 whitespace-pre-wrap text-xs text-gray-600 dark:text-gray-400">
            {t("goal_completion_prefix", { condition: goal.completion_condition })}
          </p>
        ) : null}
      </div>
      {editOpen ? <GoalEditModal goal={goal} payload={payload} queryKey={queryKey} onClose={() => setEditOpen(false)} onNotice={onNotice} /> : null}
    </section>
  )
}

function GoalIconButton({
  ariaControls,
  ariaExpanded,
  children,
  disabled,
  label,
  title,
  onClick
}: {
  ariaControls?: string
  ariaExpanded?: boolean
  children: ReactNode
  disabled: boolean
  label: string
  title: string
  onClick: () => void
}) {
  return (
    <button
      aria-controls={ariaControls}
      aria-expanded={ariaExpanded}
      aria-label={label}
      className="inline-flex h-8 w-8 items-center justify-center rounded text-gray-500 transition hover:bg-white hover:text-gray-900 focus:outline-none focus:ring-2 focus:ring-brand disabled:cursor-not-allowed disabled:opacity-45 dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-100"
      disabled={disabled}
      onClick={onClick}
      title={title}
      type="button"
    >
      {children}
    </button>
  )
}

function GoalEditModal({
  goal,
  payload,
  queryKey,
  onClose,
  onNotice
}: {
  goal: ChatGoal
  payload: ChatPayload
  queryKey: ChatQueryKey
  onClose: () => void
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [prompt, setPrompt] = useState(goal.prompt)
  const [completionCondition, setCompletionCondition] = useState(goal.completion_condition || "")
  const [approvalPolicy, setApprovalPolicy] = useState<ChatGoal["approval_policy"]>(goal.approval_policy)
  const [autoFileProposals, setAutoFileProposals] = useState(goal.auto_file_proposals)
  const [autoSubmitJobs, setAutoSubmitJobs] = useState(goal.auto_submit_jobs)
  const mode = goalMode(goal, payload)
  const agentActive = isAgentActive(payload)
  const updateGoal = useMutation({
    mutationFn: () =>
      patchChatGoal(payload.chat.id, {
        prompt,
        completion_condition: completionCondition.trim() || null,
        approval_policy: approvalPolicy,
        auto_file_proposals: mode === "planning" ? autoFileProposals : false,
        auto_submit_jobs: mode === "coding" || mode === "local" ? autoSubmitJobs : false
      }),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, updated.chat)
      onNotice(t("goal_updated_notice"))
      onClose()
    },
    onError: (error) => onNotice(errorMessage(error, t("goal_update_error")))
  })
  const submitDisabled = agentActive || updateGoal.isPending || prompt.trim().length === 0

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (submitDisabled) return
    updateGoal.mutate()
  }

  return (
    <div className="fixed inset-0 z-40 flex items-center justify-center bg-gray-950/35 p-4" onClick={onClose} role="presentation">
      <form
        aria-labelledby="goal-edit-title"
        aria-modal="true"
        className="w-full max-w-xl rounded border border-gray-200 bg-white shadow-xl dark:border-gray-700 dark:bg-gray-900"
        onClick={(event) => event.stopPropagation()}
        onSubmit={submit}
        role="dialog"
      >
        <header className="flex items-center justify-between border-b border-gray-200 px-4 py-3 dark:border-gray-700">
          <SectionHeading id="goal-edit-title">{t("goal_edit_title")}</SectionHeading>
          <button
            aria-label={t("goal_edit_close")}
            className="rounded p-1 text-gray-500 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-200"
            onClick={onClose}
            type="button"
          >
            <CloseIcon className="h-4 w-4" />
          </button>
        </header>
        <div className="space-y-4 px-4 py-4">
          {agentActive ? (
            <p className="rounded border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-100">
              {t("goal_controls_disabled_agent_active")}
            </p>
          ) : null}
          <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">
            {t("goal_prompt_label")}
            <textarea
              className="mt-1 min-h-24 w-full rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 shadow-sm focus:border-brand focus:outline-none focus:ring-2 focus:ring-brand/30 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
              disabled={agentActive || updateGoal.isPending}
              value={prompt}
              onChange={(event) => setPrompt(event.target.value)}
            />
          </label>
          <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">
            {t("goal_completion_label")}
            <textarea
              className="mt-1 min-h-20 w-full rounded border border-gray-300 bg-white px-3 py-2 text-sm text-gray-900 shadow-sm focus:border-brand focus:outline-none focus:ring-2 focus:ring-brand/30 dark:border-gray-700 dark:bg-gray-950 dark:text-gray-100"
              disabled={agentActive || updateGoal.isPending}
              value={completionCondition}
              onChange={(event) => setCompletionCondition(event.target.value)}
            />
          </label>
          <fieldset className="space-y-2">
            <legend className="text-sm font-medium text-gray-700 dark:text-gray-200">{t("goal_approval_policy_label")}</legend>
            <GoalRadio
              label={t("goal_policy_manual")}
              checked={approvalPolicy === "manual"}
              disabled={agentActive || updateGoal.isPending}
              name="goal-approval-policy"
              onChange={() => setApprovalPolicy("manual")}
            />
            <GoalRadio
              label={t("goal_policy_auto")}
              checked={approvalPolicy === "auto"}
              disabled={agentActive || updateGoal.isPending}
              name="goal-approval-policy"
              onChange={() => setApprovalPolicy("auto")}
            />
          </fieldset>
          {mode === "planning" ? (
            <fieldset className="space-y-2">
              <legend className="text-sm font-medium text-gray-700 dark:text-gray-200">{t("goal_planning_policy_label")}</legend>
              <GoalRadio
                label={t("goal_proposals_draft_only")}
                checked={!autoFileProposals}
                disabled={agentActive || updateGoal.isPending}
                name="goal-planning-policy"
                onChange={() => setAutoFileProposals(false)}
              />
              <GoalRadio
                label={t("goal_proposals_auto_file")}
                checked={autoFileProposals}
                disabled={agentActive || updateGoal.isPending}
                name="goal-planning-policy"
                onChange={() => setAutoFileProposals(true)}
              />
            </fieldset>
          ) : (
            <fieldset className="space-y-2">
              <legend className="text-sm font-medium text-gray-700 dark:text-gray-200">{t("goal_coding_policy_label")}</legend>
              <GoalRadio
                label={t("goal_jobs_draft_only")}
                checked={!autoSubmitJobs}
                disabled={agentActive || updateGoal.isPending}
                name="goal-coding-policy"
                onChange={() => setAutoSubmitJobs(false)}
              />
              <GoalRadio
                label={t("goal_jobs_auto_submit")}
                checked={autoSubmitJobs}
                disabled={agentActive || updateGoal.isPending}
                name="goal-coding-policy"
                onChange={() => setAutoSubmitJobs(true)}
              />
            </fieldset>
          )}
        </div>
        <footer className="flex items-center justify-end gap-2 border-t border-gray-200 px-4 py-3 dark:border-gray-700">
          <button
            className="rounded px-3 py-1.5 text-sm font-medium text-gray-600 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
            onClick={onClose}
            type="button"
          >
            {t("cancel")}
          </button>
          <button
            className="rounded bg-brand px-3 py-1.5 text-sm font-medium text-on-brand hover:opacity-90 disabled:cursor-not-allowed disabled:opacity-50"
            disabled={submitDisabled}
            type="submit"
          >
            {t("save")}
          </button>
        </footer>
      </form>
    </div>
  )
}

function GoalRadio({ checked, disabled, label, name, onChange }: { checked: boolean; disabled: boolean; label: string; name: string; onChange: () => void }) {
  return (
    <label className="flex items-start gap-2 rounded border border-gray-200 px-3 py-2 text-sm text-gray-700 dark:border-gray-700 dark:text-gray-200">
      <Input checked={checked} className="mt-0.5" disabled={disabled} fullWidth={false} name={name} onChange={onChange} type="radio" />
      <span>{label}</span>
    </label>
  )
}

function goalMode(goal: ChatGoal, payload: ChatPayload) {
  const snapshotMode = typeof goal.mode_snapshot?.mode === "string" ? goal.mode_snapshot.mode : null
  if (snapshotMode === "coding" || snapshotMode === "local" || snapshotMode === "planning") return snapshotMode
  return payload.chat.mode || "planning"
}

function goalStatusLabel(status: ChatGoal["status"], t: (key: string, options?: Record<string, unknown>) => string) {
  const key = status === "cancelled" ? "goal_status_stopped" : `goal_status_${status}`
  return t(key)
}

function goalPolicyLabel(goal: ChatGoal, mode: ChatMode, t: (key: string, options?: Record<string, unknown>) => string) {
  if (mode === "planning") return goal.auto_file_proposals ? t("goal_policy_auto_file_short") : t("goal_policy_draft_proposals_short")
  return goal.auto_submit_jobs ? t("goal_policy_auto_submit_short") : t("goal_policy_draft_jobs_short")
}

function goalActionNotice(action: "pause" | "resume" | "stop", t: (key: string, options?: Record<string, unknown>) => string) {
  if (action === "pause") return t("goal_paused_notice")
  if (action === "resume") return t("goal_resumed_notice")
  return t("goal_stopped_notice")
}

function PlayIcon({ className = "h-4 w-4" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="currentColor" viewBox="0 0 24 24">
      <path d="M8 5v14l11-7Z" />
    </svg>
  )
}

function PauseIcon({ className = "h-4 w-4" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="currentColor" viewBox="0 0 24 24">
      <path d="M7 5h4v14H7zM13 5h4v14h-4z" />
    </svg>
  )
}

function StopIcon({ className = "h-4 w-4" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="currentColor" viewBox="0 0 24 24">
      <path d="M6 6h12v12H6z" />
    </svg>
  )
}

// Up to the 3 most-recently-pinned messages, newest first, as truncated
// single-line previews. Clicking one reuses the bookmark scroll-to-anchor
// handler (selectBookmark) since navigating to a message is identical for
// bookmarks and pins. "View all" (rendered only when there are more than 3
// pins) opens the full Pinned tab in the workspace panel.
function PinnedMessagesBar({
  payload,
  queryKey,
  onSelectMessage,
  onViewAll
}: {
  payload: ChatPayload
  queryKey: ChatQueryKey
  onSelectMessage: (messageId: number) => void
  onViewAll: () => void
}) {
  const { t } = useT("chat")
  const search = queryKey[2]
  const pinsQuery = useChatPins(payload.chat.id, search)
  const pins = pinsQuery.data?.pins ?? []

  if (pins.length === 0) return null

  const visible = newestPins(pins, 3)
  const remaining = pins.length - visible.length

  return (
    <div
      aria-label={t("aria_pinned_messages")}
      className="flex flex-col gap-0.5 rounded border border-gray-200 bg-gray-50 p-1.5 dark:border-gray-700 dark:bg-gray-900"
      data-testid="pinned-messages-bar"
    >
      {visible.map((pin) => (
        <button
          className="flex min-w-0 items-center gap-2 rounded px-1.5 py-1 text-left text-xs text-gray-700 hover:bg-white hover:shadow-sm dark:text-gray-300 dark:hover:bg-gray-800"
          key={pin.id}
          onClick={() => onSelectMessage(pin.chat_message_id)}
          type="button"
        >
          <PinIcon className="h-3 w-3 shrink-0 text-brand" />
          <span className="min-w-0 flex-1 truncate">{pin.text || t("pinned_message_empty")}</span>
        </button>
      ))}
      {remaining > 0 ? (
        <button className="rounded px-1.5 py-0.5 text-left text-xs font-medium text-brand hover:underline" onClick={onViewAll} type="button">
          {t("pinned_messages_more", { count: remaining })}
        </button>
      ) : null}
    </div>
  )
}

function LocalDaemonBanner({ payload }: { payload: ChatPayload }) {
  const { t } = useT("chat")
  const { copied, copy } = useCopyToClipboard(2000)
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)

  const daemonState = payload.chat.local_daemon_state ?? null
  const copyButtonClassName =
    daemonState === "disconnected"
      ? "rounded border border-amber-300 bg-white px-2 py-1 text-xs font-medium text-amber-800 transition hover:bg-amber-50 hover:text-amber-950 dark:border-amber-700 dark:bg-amber-950 dark:text-amber-100 dark:hover:bg-amber-900 disabled:cursor-not-allowed disabled:opacity-50"
      : "rounded border border-gray-300 bg-white px-2 py-1 text-xs font-medium text-gray-600 transition hover:bg-gray-50 hover:text-gray-800 dark:border-gray-600 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-gray-100 disabled:cursor-not-allowed disabled:opacity-50"
  const chatId = payload.chat.id

  const sessionQuery = useQuery({
    queryKey: ["local-daemon-session", chatId],
    queryFn: () => createLocalDaemonSession(chatId),
    enabled: daemonState !== "connected" && isDesktop,
    staleTime: Infinity
  })
  const session = sessionQuery.data?.daemon_session
  const command = session?.auth_token ? t("local_daemon_command", { chatSessionId: session.chat_session_id, authToken: session.auth_token }) : null

  function copyCommand() {
    if (!command) return
    copy(command)
  }

  if (daemonState === "connected") return null

  if (daemonState === "disconnected") {
    return (
      <section className="rounded border border-amber-200 bg-white p-4 text-sm text-amber-900 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-100">
        <div className="font-semibold">{t("local_daemon_disconnected_title")}</div>
        <p className="mt-1">{t(isDesktop ? "local_daemon_disconnected_body" : "local_daemon_disconnected_mobile_body")}</p>
        {isDesktop ? (
          <>
            <div className="mt-3 flex items-center gap-2">
              <code className="rounded bg-amber-50 px-2 py-1 font-mono text-xs text-amber-950 dark:bg-amber-900 dark:text-amber-100">
                {command ?? t("local_daemon_command_loading")}
              </code>
              <button className={copyButtonClassName} disabled={!command} onClick={copyCommand} type="button">
                {copied ? t("local_daemon_copied") : t("local_daemon_copy")}
              </button>
            </div>
            {sessionQuery.isError ? <p className="mt-2 text-red-600 dark:text-red-400">{t("local_daemon_session_error")}</p> : null}
          </>
        ) : null}
      </section>
    )
  }

  const notConnectedPanelClassName =
    "rounded border border-gray-200 bg-gray-50 p-4 text-sm text-gray-700 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300"

  return (
    <section className={notConnectedPanelClassName}>
      <div className="font-semibold">{t("local_daemon_not_connected_title")}</div>
      <p className="mt-1">{t(isDesktop ? "local_daemon_not_connected_body" : "local_daemon_not_connected_mobile_body")}</p>
      {isDesktop ? (
        <>
          <div className="mt-3 flex items-center gap-2">
            <code className="rounded bg-gray-100 px-2 py-1 font-mono text-xs text-gray-800 dark:bg-gray-800 dark:text-gray-200">
              {command ?? t("local_daemon_command_loading")}
            </code>
            <button className={copyButtonClassName} disabled={!command} onClick={copyCommand} type="button">
              {copied ? t("local_daemon_copied") : t("local_daemon_copy")}
            </button>
          </div>
          {sessionQuery.isError ? <p className="mt-2 text-red-600 dark:text-red-400">{t("local_daemon_session_error")}</p> : null}
        </>
      ) : null}
    </section>
  )
}
