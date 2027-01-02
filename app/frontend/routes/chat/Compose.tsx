import { useComposerActions } from "./composerActions"
import { ActionForm } from "./ActionForm"
import type {
  ChatComposeAttachment,
  ChatSystemAction,
  ChatSystemCommandAction,
  ChatSystemCommandHandlers,
  PendingSlashCommandConfirmation,
  WalkthroughDraft
} from "./composeTypes"
import type { Subscription } from "@rails/actioncable"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { ClipboardEvent as ReactClipboardEvent, DragEvent, FormEvent, KeyboardEvent, MouseEvent as ReactMouseEvent } from "react"
import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { useNavigate } from "react-router-dom"
import { GeminiSetupSheet } from "../../components/GeminiSetupSheet"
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
} from "../../components/WalkthroughRecorder"
import {
  isWalkthroughVideoFile,
  MAX_WALKTHROUGH_BYTES,
  MAX_WALKTHROUGH_DURATION_SECONDS,
  measureVideoDuration,
  retryVideoWalkthrough,
  uploadVideoWalkthrough
} from "../../api/videoWalkthroughs"
import { MAX_TRANSCRIPTION_BYTES, MIN_TRANSCRIPTION_BYTES, startChatAudioStream, transcribeChatAudio } from "../../api/speechToText"
import { getAppConsumer } from "../../lib/actionCable"
import { ApiError } from "../../api/client"
import { mergeChatPayloadUpdate, refreshRecentChats, updateRecentChatCache } from "../../lib/chatCache"
import {
  branchChat,
  chatMessageWasDelivered,
  addChatAgent,
  cancelChatShellCommand,
  clearChatHistory,
  createChat,
  createChatShellCommand,
  createChatTopicBookmark,
  createScratchpadItem,
  deleteQueuedChatMessage,
  enqueueChatMessage,
  fetchChatMentionables,
  fetchChatWhiteboardVersion,
  fetchNewChat,
  NEW_CHAT_PICKER_STALE_TIME,
  patchChatGoal,
  patchChatWhiteboard,
  pauseChatGoal,
  rejectChatProposal,
  renameChat,
  resumeChatGoal,
  scheduleChatMessage,
  sendChatMessage,
  shareChat,
  stopChat,
  stopChatGoal,
  updateChatEffort,
  updateChatMode,
  updateChatModel,
  updateChatPinned,
  updateChatRepository,
  updateQueuedChatMessage,
  uploadChatAttachment,
  upsertChatGoal,
  type ChatBranchPayload,
  type ChatCreatedPayload,
  type ChatDraftMessage,
  type ChatMode,
  type ChatMentionable,
  type ChatPayload,
  type ChatPayloadUpdate,
  type ChatPendingAction,
  type ChatPendingActionGroup,
  type ChatProposal,
  type ChatQueuedMessage,
  type ChatRepository,
  type ChatShellCommandRecord,
  type ShareChatPayload
} from "../../api/chats"
import { fetchJobDetail, postJobCommand } from "../../api/jobs"
import { Button } from "../../components/Button"
import { Avatar } from "../../components/Avatar"
import { CloseIcon } from "../../components/CloseIcon"
import { ChevronIcon } from "../../components/ChevronIcon"
import { Input } from "../../components/Input"
import { EnqueueIcon } from "../../components/EnqueueIcon"
import { ImageAnnotationModal } from "../../components/ImageAnnotationModal"
import { SendIcon } from "../../components/SendIcon"
import { StopIcon } from "../../components/StopIcon"
import {
  filterSlashCommands,
  findSlashCommand,
  repoSkillCommands,
  slashCommandDescription,
  slashCommandPrompt,
  slashCommandQuery,
  slashCommandSignature,
  type SlashCommand,
  type SlashCommandMatch
} from "../../lib/slashCommands"
import { bangCommandText, isBangCommandMode } from "../../lib/bangCommand"
import { fetchRepositorySkillCommands } from "../../api/skills"
import { formatScheduledTime, parseScheduleCommandArgs } from "../../lib/scheduleTime"
import { useBugReportTrigger } from "../../lib/bugReportContext"
import { chatTranscriptBugReportAttachment } from "../../lib/chatBugReportAttachments"
import { useT } from "../../hooks/useT"
import i18n from "../../i18n"
import { errorMessage } from "../../lib/errorMessage"
import { reportHandledError } from "../../lib/handledErrorReporting"
import { syrusShellBridge } from "../../lib/desktopShell"
import { SAVE_DRAFTS_EVENT } from "../../lib/appUpdate"
import {
  type ChatDraftAttachmentsChangedDetail,
  CHAT_COMPOSER_DRAFT_RESTORED_EVENT,
  CHAT_DRAFT_ATTACHMENTS_CHANGED_EVENT,
  type ChatQueryKey,
  chatAttachmentTypeAllowed,
  isChatRasterImage,
  CHAT_ATTACHMENT_MAX_BYTES,
  CHAT_ATTACHMENT_MAX_COUNT,
  CHAT_ATTACHMENT_TOTAL_MAX_BYTES,
  CHAT_COMPOSE_MAX_ROWS,
  CHAT_DRAFT_KEY_PREFIX,
  GHOST_SUGGESTION_TAB_GRACE_MS
} from "./constants"
import {
  appendSearch,
  chatDisplayTitle,
  contentRecord,
  currentRecentChat,
  isDesktopChatViewport,
  numericArg,
  parsePixelValue,
  providerLabel,
  withRoutePrefix
} from "./utils"
import { ScratchpadPanel } from "./ScratchpadPanel"
import { getDraftAttachments, setDraftAttachments } from "./attachmentDraftStore"
import {
  acknowledgeInFlightComposerDraft,
  clearInFlightComposerDraft,
  getInFlightComposerDraft,
  inFlightComposerDraftWasAcknowledged,
  setInFlightComposerDraft,
  subscribeToInFlightComposerDraftAcknowledgments
} from "./inFlightComposerDraftStore"
import { lastAssistantRenderedMessage } from "./streamBuilders"
import { AcceptSuggestionIcon, PencilIcon, UploadIcon } from "./icons"
import { isAgentActive } from "./messageDisplay"
import { storeWorkspacePreference } from "./workspaceTabs"
import { JobEpicPickerPopup } from "./JobEpicPickerPopup"
import {
  acknowledgeNativeIntake,
  finishNativeScreencast,
  importNativeIntake,
  nativeCaptureAvailable,
  requestNativeCapture,
  type NativeCaptureSource
} from "./nativeIntake"
import { ScheduleMessageModal } from "./ScheduleMessageModal"
import { PendingActionCard, PendingActionGroupCard } from "./ProposalCards"

type SubmittedChatDraft = {
  enqueue?: boolean
  messageText: string
  composerText: string
  attachments: ChatComposeAttachment[]
  chatProvider?: string | null
  clientIdempotencyKey: string
}

type ComposerDraftSnapshot = {
  composerText: string
  attachments: ChatComposeAttachment[]
  clientIdempotencyKey?: string
}

type ComposerHistoryMode = {
  draft: string
  index: number
}

const CHAT_HISTORY_LIMIT = 50
const CHAT_HISTORY_KEY_PREFIX = "syrus.chat.history."
const SHELL_COMMAND_RUNNING_BANNER_CLASSNAME =
  "flex min-w-0 items-center gap-2 rounded border border-warning-border bg-warning-surface px-3 py-1.5 text-xs text-warning-text shadow-sm"
const STOP_BUTTON_CLASS =
  "inline-flex h-11 items-center justify-center rounded border border-danger-border bg-surface px-3 text-sm font-medium text-danger-text hover:bg-danger-surface disabled:text-text-muted"
const COMPOSER_SHELL_CLASS =
  "relative w-full rounded-3xl border border-gray-200 bg-white p-2 shadow-lg transition-shadow sm:p-3 dark:border-gray-700 dark:bg-gray-950"
const COMPOSER_ICON_BUTTON_CLASS =
  "flex h-8 min-h-11 w-8 min-w-11 shrink-0 items-center justify-center rounded border border-transparent bg-transparent p-1 transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand focus-visible:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-40 sm:min-h-0 sm:min-w-0 dark:focus-visible:ring-offset-gray-950"
const COMPOSER_BUTTON_HOVER_CLASS = "hover:bg-gray-100 dark:hover:bg-gray-800"
const COMPOSER_SELECTOR_TRIGGER_CLASS =
  "min-h-11 !border-transparent !bg-transparent !gap-1 !px-1.5 hover:!border-border hover:!bg-surface-raised focus-visible:!border-brand data-[open=true]:!border-border data-[open=true]:!bg-surface sm:min-h-0 sm:!px-2.5"

type PendingActionCarouselItem = { key: string; type: "action"; action: ChatPendingAction } | { key: string; type: "group"; group: ChatPendingActionGroup }

const ACTION_CAROUSEL_SWIPE_THRESHOLD = 48

export function PendingActionCarousel({
  items,
  queryKey,
  onNotice
}: {
  items: PendingActionCarouselItem[]
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("chat")
  const [selectedKey, setSelectedKey] = useState<string | null>(() => items[0]?.key ?? null)
  const [collapsed, setCollapsed] = useState(false)
  const previousKeysRef = useRef(items.map((item) => item.key))
  const touchStartRef = useRef<{ x: number; y: number } | null>(null)
  const carouselRef = useRef<HTMLElement | null>(null)
  const focusWithinRef = useRef(false)
  const matchingIndex = items.findIndex((item) => item.key === selectedKey)
  const previousIndex = Math.max(0, previousKeysRef.current.indexOf(selectedKey || ""))
  const selectedIndex = matchingIndex >= 0 ? matchingIndex : Math.min(previousIndex, Math.max(0, items.length - 1))
  const selectedItem = items[selectedIndex]
  const single = items.length === 1

  useEffect(() => {
    const keys = items.map((item) => item.key)
    if (items.length === 0) {
      setSelectedKey(null)
    } else if (!selectedKey || !keys.includes(selectedKey)) {
      setSelectedKey(items[Math.min(previousIndex, items.length - 1)].key)
      if (focusWithinRef.current) requestAnimationFrame(() => carouselRef.current?.focus())
    }
    previousKeysRef.current = keys
  }, [items, previousIndex, selectedKey])

  if (!selectedItem) return null

  const navigate = (direction: -1 | 1) => {
    const nextIndex = (selectedIndex + direction + items.length) % items.length
    setSelectedKey(items[nextIndex].key)
  }

  return (
    <section
      aria-label={t("pending_action_carousel_label")}
      className="rounded-lg border border-border bg-surface p-2 shadow-lg motion-safe:transition-opacity"
      data-testid="pending-action-carousel"
      onBlurCapture={(event) => {
        focusWithinRef.current = event.relatedTarget instanceof Node && event.currentTarget.contains(event.relatedTarget)
      }}
      onFocusCapture={() => {
        focusWithinRef.current = true
      }}
      onKeyDown={(event) => {
        if (collapsed || event.target !== event.currentTarget) return
        if (event.key === "ArrowLeft") {
          event.preventDefault()
          navigate(-1)
        } else if (event.key === "ArrowRight") {
          event.preventDefault()
          navigate(1)
        }
      }}
      onTouchStart={(event) => {
        const touch = event.touches[0]
        touchStartRef.current = touch ? { x: touch.clientX, y: touch.clientY } : null
      }}
      onTouchEnd={(event) => {
        const start = touchStartRef.current
        const touch = event.changedTouches[0]
        touchStartRef.current = null
        if (collapsed || !start || !touch || items.length < 2) return
        const deltaX = touch.clientX - start.x
        const deltaY = touch.clientY - start.y
        if (Math.abs(deltaX) < ACTION_CAROUSEL_SWIPE_THRESHOLD || Math.abs(deltaX) <= Math.abs(deltaY) * 1.25) return
        navigate(deltaX < 0 ? 1 : -1)
      }}
      style={{ touchAction: "pan-y" }}
      tabIndex={0}
      ref={carouselRef}
    >
      <div className={`${collapsed ? "" : "mb-2"} flex min-w-0 items-center justify-between gap-2 px-1`}>
        <span aria-live="polite" className="min-w-0 truncate whitespace-nowrap text-xs font-medium text-text-muted">
          {single
            ? t("pending_action_count", { count: items.length })
            : `${t("pending_action_carousel_label")} · ${t("pending_action_carousel_position", { current: selectedIndex + 1, total: items.length })}`}
        </span>
        <div className="flex shrink-0 gap-1">
          {!collapsed && items.length > 1 ? (
            <>
              <button
                aria-label={t("pending_action_carousel_previous")}
                className="flex h-9 w-9 items-center justify-center rounded border border-border bg-surface hover:bg-surface-raised focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand"
                onClick={() => navigate(-1)}
                type="button"
              >
                <span aria-hidden="true">←</span>
              </button>
              <button
                aria-label={t("pending_action_carousel_next")}
                className="flex h-9 w-9 items-center justify-center rounded border border-border bg-surface hover:bg-surface-raised focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand"
                onClick={() => navigate(1)}
                type="button"
              >
                <span aria-hidden="true">→</span>
              </button>
            </>
          ) : null}
          <button
            aria-expanded={!collapsed}
            aria-label={t(collapsed ? "pending_action_expand" : "pending_action_collapse")}
            className="flex h-9 w-9 items-center justify-center rounded border border-border bg-surface hover:bg-surface-raised focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand"
            onClick={() => setCollapsed((value) => !value)}
            title={t(collapsed ? "pending_action_expand" : "pending_action_collapse")}
            type="button"
          >
            <ChevronIcon className={`h-4 w-4 transition-transform ${collapsed ? "-rotate-90" : "rotate-90"}`} />
          </button>
        </div>
      </div>
      {collapsed ? null : (
        <div
          key={selectedItem.key}
          className="motion-safe:animate-chat-message-in max-md:max-h-[min(50dvh,calc(var(--chat-visual-viewport-height,100dvh)-12rem))] max-md:overflow-y-auto max-md:overscroll-contain"
          data-testid="pending-action-carousel-body"
        >
          {selectedItem.type === "action" ? (
            <PendingActionCard pendingAction={selectedItem.action} queryKey={queryKey} onNotice={onNotice} />
          ) : (
            <PendingActionGroupCard pendingActionGroup={selectedItem.group} queryKey={queryKey} onNotice={onNotice} />
          )}
        </div>
      )}
    </section>
  )
}

// Chat composer extracted from Chat.tsx: the Compose input component and its whole
// support cast — the report-issue dialog, the slash-command palette/confirmation,
// the queued-message list, the stop-generation button, and the compose-only
// textarea/enter/proposal helpers. Compose is the entry point ChatColumn renders.
// Depends only on leaf modules and shared UI imports; unused header imports pruned.

function byteSizeBucket(size: number): string {
  if (size < 100_000) return "under_100kb"
  if (size < 1_000_000) return "under_1mb"
  if (size < 10_000_000) return "under_10mb"
  return "over_10mb"
}

export function Compose({
  autoFocus = false,
  canLoadEarlierMessages = false,
  chatId,
  commandHandlers,
  floating = true,
  hideScratchpadControls = false,
  onComposerHeightChange,
  onLoadEarlierMessages,
  payload,
  prefix,
  queryKey,
  onNotice,
  onMessageSent
}: {
  autoFocus?: boolean
  canLoadEarlierMessages?: boolean
  chatId: string
  commandHandlers: ChatSystemCommandHandlers
  floating?: boolean
  hideScratchpadControls?: boolean
  onComposerHeightChange?: (height: number | null) => void
  onLoadEarlierMessages?: () => boolean
  payload: ChatPayload
  prefix: string
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
  onMessageSent?: (details: { hadImageAttachments: boolean }) => void
}) {
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const { t } = useT("chat")
  const providerLabels = useMemo(
    () => Object.fromEntries((payload.chat.chat_provider_options || []).map((option) => [option.value, option.label])),
    [payload.chat.chat_provider_options]
  )
  // The video_walkthroughs plugin is its own feature flag: it contributes the
  // upload path only while enabled, so its absence is what hides every video
  // intake path (drag-in, picker, recorder) without core knowing why.
  const walkthroughsEnabled = Boolean(payload.paths.app_video_walkthroughs_path)
  const [text, setText] = useState(() => {
    try {
      return window.localStorage.getItem(CHAT_DRAFT_KEY_PREFIX + chatId) || ""
    } catch (_error) {
      return ""
    }
  })
  const [composerHistory, setComposerHistory] = useState<string[]>(() => readComposerHistory(chatId))
  const [historyMode, setHistoryMode] = useState<ComposerHistoryMode | null>(null)
  const [attachments, setAttachments] = useState<ChatComposeAttachment[]>(() => getDraftAttachments(chatId))
  const submittedDraftRef = useRef<ComposerDraftSnapshot | null>(null)
  const submittedGoalDraftRef = useRef<ComposerDraftSnapshot | null>(null)
  const [annotatingIndex, setAnnotatingIndex] = useState<number | null>(null)
  const [annotationError, setAnnotationError] = useState<{ message: string; retry: () => void } | null>(null)
  const [attachmentError, setAttachmentError] = useState<string | null>(null)
  // Picker, drop, annotation and native imports can overlap. Keep draft
  // actions blocked until the last intake has settled.
  const [pendingMedia, setPendingMedia] = useState(0)
  function trackMedia<T>(work: Promise<T>) {
    setPendingMedia((count) => count + 1)
    return work.finally(() => setPendingMedia((count) => count - 1))
  }
  const [isDragOver, setIsDragOver] = useState(false)
  const [pendingConfirmation, setPendingConfirmation] = useState<PendingSlashCommandConfirmation | null>(null)
  const [activeCommandIndex, setActiveCommandIndex] = useState(0)
  const [activeMentionIndex, setActiveMentionIndex] = useState(0)
  const [clearConfirmationOpen, setClearConfirmationOpen] = useState(false)
  const [scheduleModal, setScheduleModal] = useState<{ time: string; body: string; fromDraft?: boolean } | null>(null)
  const bugReportTrigger = useBugReportTrigger()
  const [attachmentPopoverOpen, setAttachmentPopoverOpen] = useState(false)
  // One walkthrough video per message (v1). The chip above the composer
  // narrates its lifecycle: ready -> uploading(pct) -> analyzing -> failed;
  // an analyzed walkthrough clears the chip (its turn appears in the thread).
  const [walkthrough, setWalkthrough] = useState<WalkthroughDraft | null>(null)
  // Retain identity across request-state renders, but retire the submitted
  // snapshot on any edit or media intake, even if the text later matches.
  const currentDraft = useMemo(() => ({ composerText: text, attachments, walkthrough, pendingMedia }), [text, attachments, walkthrough, pendingMedia])
  const currentDraftRef = useRef<ComposerDraftSnapshot>(currentDraft)
  currentDraftRef.current = currentDraft
  const [nativeScreencastRecording, setNativeScreencastRecording] = useState(false)
  // Reassuring lines the chip rotates through while Gemini analyzes — the wait
  // can run minutes, so a single frozen line reads as stuck. The first entry is
  // the original static copy so nothing regresses if rotation is suppressed
  // (single message / prefers-reduced-motion).
  const walkthroughAnalyzingHints = useMemo(
    () => [
      t("walkthrough_analyzing"),
      t("walkthrough_analyzing_narration"),
      t("walkthrough_analyzing_issues"),
      t("walkthrough_analyzing_screenshots"),
      t("walkthrough_analyzing_finishing")
    ],
    [t]
  )
  const [geminiSheetOpen, setGeminiSheetOpen] = useState(false)
  const pendingVideoRef = useRef<{ file: File; nativeIntakeId?: string } | null>(null)
  const walkthroughKeyRef = useRef(0)
  const [scratchpadOpen, setScratchpadOpen] = useState(false)
  // the chat shell-command cancellation feature `!` command mode (Coding Mode and Local Mode): the shell command
  // this composer instance is tracking, seeded from the payload's
  // `chat_shell_command_in_flight` so a Compose remount (e.g. crossing the
  // desktop/mobile layout breakpoint mid-command)
  // rehydrates the stop control instead of losing it. Local state still
  // drives the UI moment-to-moment (immediate feedback on submit/cancel,
  // before the next full payload refetch); cleared once the completion
  // message (`chat_shell_command_id` matching) shows up in the transcript
  // below.
  const [shellCommand, setShellCommand] = useState<ChatShellCommandRecord | null>(() => payload.chat_shell_command_in_flight ?? null)
  const [pickerMode, setPickerMode] = useState<{ kind: "job" | "epic"; filterByPr?: boolean; jobState?: string; onSelect: (id: string) => void } | null>(null)
  const textareaRef = useRef<HTMLTextAreaElement | null>(null)
  const ghostSuggestionTextRef = useRef<HTMLSpanElement | null>(null)
  const ghostSuggestionAcceptRef = useRef<HTMLButtonElement | null>(null)
  const fileInputRef = useRef<HTMLInputElement | null>(null)
  const attachmentPopoverRef = useRef<HTMLDivElement | null>(null)
  const addAttachmentButtonRef = useRef<HTMLButtonElement | null>(null)
  const formRef = useRef<HTMLFormElement | null>(null)
  const composerBannerStackRef = useRef<HTMLDivElement | null>(null)
  const selectedChatProviderChatIdRef = useRef(chatId)
  const submitWithEnter = useSubmitChatWithEnter()
  const search = queryKey[2]
  const agentActive = isAgentActive(payload)
  const newChatForm = payload.messages.length === 0 && payload.pending_actions.length === 0 && !agentActive
  const [newChatRepositoryId, setNewChatRepositoryId] = useState(() => (payload.chat.repository ? String(payload.chat.repository.id) : ""))
  const [selectedChatProvider, setSelectedChatProvider] = useState(() => payload.chat.chat_provider || payload.chat.effective_chat_provider || "")
  const queuedMessages = payload.queued_messages || []
  const [dismissedSuggestion, setDismissedSuggestion] = useState<string | null>(null)
  const suggestionShownAtRef = useRef(0)
  // The repository's resolved skill set (built-ins ∪ .syrus/skills/*,
  // shadowed correctly) drives this chat's available slash commands —
  // computed dynamically per chat rather than hardcoded, since repo-local
  // skills vary per repo. No repository attached means no skill commands.
  const repositoryId = payload.chat.repository?.id
  const newChatRepositories = useQuery({
    queryKey: ["chats", "new"],
    queryFn: fetchNewChat,
    enabled: newChatForm,
    staleTime: NEW_CHAT_PICKER_STALE_TIME
  })
  const updateRepository = useMutation({
    mutationFn: (nextRepositoryId: string) => updateChatRepository(chatId, nextRepositoryId || null),
    onSuccess: (updated) => {
      const merged = mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, currentRecentChat(merged))
      void queryClient.invalidateQueries({ queryKey })
      onNotice(null)
    },
    onError: (error) => {
      setNewChatRepositoryId(payload.chat.repository ? String(payload.chat.repository.id) : "")
      onNotice(errorMessage(error, t("repository_update_error")))
    }
  })
  const repositorySkills = useQuery({
    queryKey: ["repositories", String(repositoryId), "skills", "commands"],
    queryFn: () => fetchRepositorySkillCommands(String(repositoryId)),
    enabled: repositoryId != null,
    staleTime: 5 * 60_000
  })
  const dynamicSkillCommands = useMemo(() => repoSkillCommands(repositorySkills.data?.skills ?? []), [repositorySkills.data])
  const slashCommandContext = useMemo(
    () => ({ chat: { pinned: payload.chat.pinned, system_kind: payload.chat.system_kind }, dynamicCommands: dynamicSkillCommands }),
    [payload.chat.pinned, payload.chat.system_kind, dynamicSkillCommands]
  )
  const commandQuery = slashCommandQuery(text)
  const matchingCommands = useMemo(
    () => (commandQuery == null ? [] : filterSlashCommands(commandQuery, slashCommandContext)),
    [commandQuery, slashCommandContext]
  )
  const bangCommandModeActive = (payload.chat.mode === "coding" || payload.chat.mode === "local") && isBangCommandMode(text)
  const shellCommandRunning = shellCommand?.running ?? false
  const pendingProposals = useMemo(() => {
    const seenIds = new Set<number>()
    return payload.messages.filter((item): item is typeof item & { proposal: ChatProposal } => {
      if (item.type !== "message" || item.proposal?.proposed !== true) return false
      if (seenIds.has(item.proposal.id)) return false
      seenIds.add(item.proposal.id)
      return true
    })
  }, [payload.messages])
  const pendingProposalCount = payload.pending_proposal_count ?? pendingProposals.length
  const pendingActionCarouselItems = useMemo<PendingActionCarouselItem[]>(
    () => [
      ...payload.pending_actions.map((action) => ({ key: `action:${action.id}`, type: "action" as const, action })),
      ...(payload.pending_action_groups || []).map((group) => ({ key: `group:${group.id}`, type: "group" as const, group }))
    ],
    [payload.pending_actions, payload.pending_action_groups]
  )
  const composerBannerStackVisible = pendingProposalCount > 0 || shellCommandRunning || pendingActionCarouselItems.length > 0
  const [jumpIndex, setJumpIndex] = useState(0)
  const dictationRangeRef = useRef<{ start: number; end: number } | null>(null)
  const dictation = useChatDictation({
    chatId: payload.chat.id,
    capability: payload.speech_to_text ?? UNAVAILABLE_SPEECH_TO_TEXT,
    paths: {
      batch: payload.paths.app_speech_to_text_batch_path,
      stream: payload.paths.app_speech_to_text_stream_path
    },
    onTranscript: applyDictationTranscript,
    onTranscriptComplete: () => {
      dictationRangeRef.current = null
    }
  })

  useEffect(() => {
    if (historyMode) return

    if (text.length > 0) {
      storeWorkspacePreference(CHAT_DRAFT_KEY_PREFIX + chatId, text)
      return
    }

    try {
      window.localStorage.removeItem(CHAT_DRAFT_KEY_PREFIX + chatId)
    } catch (_error) {
      // Local storage can be unavailable in hardened browser modes.
    }
  }, [chatId, historyMode, text])

  useEffect(() => {
    const saveDraft = () => {
      const draft = currentDraftRef.current
      if (draft.composerText.length > 0) storeWorkspacePreference(CHAT_DRAFT_KEY_PREFIX + chatId, draft.composerText)
      setDraftAttachments(chatId, draft.attachments)
    }
    window.addEventListener(SAVE_DRAFTS_EVENT, saveDraft)
    return () => window.removeEventListener(SAVE_DRAFTS_EVENT, saveDraft)
  }, [chatId])

  useEffect(() => {
    setComposerHistory(readComposerHistory(chatId))
    setHistoryMode(null)
  }, [chatId])

  useEffect(() => {
    setNewChatRepositoryId(payload.chat.repository ? String(payload.chat.repository.id) : "")
  }, [chatId, payload.chat.repository])

  useEffect(() => {
    if (selectedChatProviderChatIdRef.current === chatId && newChatForm) return

    selectedChatProviderChatIdRef.current = chatId
    setSelectedChatProvider(payload.chat.chat_provider || payload.chat.effective_chat_provider || "")
  }, [chatId, newChatForm, payload.chat.chat_provider, payload.chat.effective_chat_provider])

  // Mirrors the text-draft effect above, but through the in-memory
  // attachmentDraftStore rather than localStorage — see that module for why.
  useEffect(() => {
    setDraftAttachments(chatId, attachments)
  }, [chatId, attachments])

  useEffect(() => {
    const importItems = () => {
      if (!nativeCaptureAvailable()) return
      void trackMedia(
        importNativeIntake(
          chatId,
          currentDraftRef.current.attachments,
          (value) => setText((current) => (current ? `${current}\n${value}` : value)),
          (attachment) => setAttachments((current) => (current.some((entry) => entry.id === attachment.id) ? current : [...current, attachment])),
          (error) => setAttachmentError(t(error === "policy" ? "native_capture_policy_error" : "attachment_read_error")),
          (file, nativeIntakeId) => intakeWalkthroughVideo(file, { nativeIntakeId })
        )
      )
    }
    window.addEventListener("syrus:native-intake-ready", importItems)
    importItems()
    return () => window.removeEventListener("syrus:native-intake-ready", importItems)
  }, [chatId, t])

  // Unblocks the composer once ChatShellCommandJob's completion message shows
  // up in the transcript (it always posts one, on success, failure, or
  // cancellation — see ChatShellCommandJob#post_result_message!). There is no
  // status-polling endpoint for a running command, so the existing live
  // message feed is the only completion signal.
  useEffect(() => {
    const inFlight = payload.chat_shell_command_in_flight
    if (inFlight?.running) setShellCommand(inFlight)
  }, [payload.chat_shell_command_in_flight])

  useEffect(() => {
    if (!shellCommand) return
    const finished = payload.messages.some((item) => contentRecord(item.content)?.chat_shell_command_id === shellCommand.id)
    if (finished) setShellCommand(null)
  }, [payload.messages, shellCommand])

  function clearComposerDraft() {
    currentDraftRef.current = { composerText: "", attachments: [] }
    setText("")
    setAttachments([])
    setAttachmentError(null)
    setHistoryMode(null)
    try {
      window.localStorage.removeItem(CHAT_DRAFT_KEY_PREFIX + chatId)
    } catch (_error) {
      // Local storage can be unavailable in hardened browser modes.
    }
    setDraftAttachments(chatId, [])
  }

  function composerDraftSnapshot(): ComposerDraftSnapshot {
    return { composerText: text, attachments }
  }

  function restoreComposerDraft(draft: ComposerDraftSnapshot) {
    currentDraftRef.current = draft
    setText(draft.composerText)
    setAttachments(draft.attachments)
    setAttachmentError(null)
  }

  function persistComposerDraft(draft: ComposerDraftSnapshot) {
    if (draft.composerText.length > 0) storeWorkspacePreference(CHAT_DRAFT_KEY_PREFIX + chatId, draft.composerText)
    setDraftAttachments(chatId, draft.attachments)
  }

  function draftHasContent(draft: ComposerDraftSnapshot) {
    return draft.composerText.length > 0 || draft.attachments.length > 0
  }

  function finishSubmittedDraft(draft: ComposerDraftSnapshot, succeeded: boolean) {
    if (succeeded) return clearInFlightComposerDraft(chatId, draft)
    if (getInFlightComposerDraft(chatId) !== draft) return false

    let storedText = ""
    try {
      storedText = window.localStorage.getItem(CHAT_DRAFT_KEY_PREFIX + chatId) || ""
    } catch (_error) {
      // Local storage can be unavailable in hardened browser modes.
    }
    const storedDraft = { composerText: storedText, attachments: getDraftAttachments(chatId) }
    if (draftHasContent(currentDraftRef.current) || draftHasContent(storedDraft)) return true

    persistComposerDraft(draft)
    restoreComposerDraft(draft)
    window.dispatchEvent(new CustomEvent(CHAT_COMPOSER_DRAFT_RESTORED_EVENT, { detail: { chatId } }))
    return true
  }

  function sendComposerDraft(composerText: string, messageText = slashCommandPrompt(composerText, slashCommandContext), enqueue = false) {
    const previousAttempt = getInFlightComposerDraft(chatId)
    const retryingPreviousAttempt =
      previousAttempt?.composerText === composerText && JSON.stringify(previousAttempt.attachments) === JSON.stringify(attachments)
    const draft = {
      enqueue,
      messageText,
      composerText,
      attachments,
      chatProvider: newChatForm ? selectedChatProvider : null,
      clientIdempotencyKey: retryingPreviousAttempt && previousAttempt.clientIdempotencyKey ? previousAttempt.clientIdempotencyKey : crypto.randomUUID()
    }
    submittedDraftRef.current = draft
    setInFlightComposerDraft(chatId, draft)
    clearComposerDraft()
    setHistoryMode(null)
    setPendingConfirmation(null)
    send.mutate(draft)
  }

  function rememberSubmittedPrompt(prompt: string | undefined | null) {
    setComposerHistory(writeComposerHistory(chatId, prompt))
  }

  const send = useMutation({
    mutationFn: (draft: SubmittedChatDraft) =>
      agentActive || draft.enqueue
        ? enqueueChatMessage(appendSearch(payload.paths.app_enqueue_message_path, search), draft.messageText, draft.attachments, draft.clientIdempotencyKey)
        : sendChatMessage(
            appendSearch(payload.paths.app_message_path, search),
            draft.messageText,
            draft.attachments,
            draft.chatProvider,
            draft.clientIdempotencyKey
          ),
    onSuccess: (updated, draft) => {
      submittedDraftRef.current = null
      finishSubmittedDraft(draft, true)
      rememberSubmittedPrompt(draft.messageText)
      onMessageSent?.({ hadImageAttachments: draft.attachments.some((attachment) => isChatRasterImage(attachment.mimeType)) })
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, currentRecentChat(updated) || updated.chat, { prepend: true })
      setPendingConfirmation(null)
      onNotice(null)
    },
    onError: async (error, draft) => {
      submittedDraftRef.current = null
      if (inFlightComposerDraftWasAcknowledged(draft)) {
        clearInFlightComposerDraft(chatId, draft)
        onNotice(null)
        queueMicrotask(() => send.reset())
        return
      }
      if (draft.clientIdempotencyKey) {
        try {
          if (await chatMessageWasDelivered(chatId, draft.clientIdempotencyKey)) {
            acknowledgeInFlightComposerDraft(chatId, draft.clientIdempotencyKey)
            clearInFlightComposerDraft(chatId, draft)
            if (
              currentDraftRef.current.composerText === draft.composerText &&
              JSON.stringify(currentDraftRef.current.attachments) === JSON.stringify(draft.attachments)
            )
              clearComposerDraft()
            onNotice(null)
            queueMicrotask(() => send.reset())
            return
          }
        } catch (_deliveryStatusError) {
          // A failed status check leaves delivery ambiguous, so preserve the
          // original draft and idempotency key for a safe retry.
        }
      }
      if (finishSubmittedDraft(draft, false)) onNotice(errorMessage(error, t("message_send_error")))
    }
  })
  const resetSend = send.reset
  useEffect(
    () =>
      subscribeToInFlightComposerDraftAcknowledgments(chatId, (inFlight) => {
        clearInFlightComposerDraft(chatId, inFlight)
        if (
          currentDraftRef.current.composerText === inFlight.composerText &&
          JSON.stringify(currentDraftRef.current.attachments) === JSON.stringify(inFlight.attachments)
        )
          clearComposerDraft()
        submittedDraftRef.current = null
        resetSend()
        onNotice(null)
      }),
    [chatId, onNotice, resetSend]
  )
  useEffect(() => {
    const inFlight = getInFlightComposerDraft(chatId)
    if (!inFlight?.clientIdempotencyKey) return
    if (!payload.messages.some((message) => message.client_idempotency_key === inFlight.clientIdempotencyKey)) return

    acknowledgeInFlightComposerDraft(chatId, inFlight.clientIdempotencyKey)
    clearInFlightComposerDraft(chatId, inFlight)
    if (
      currentDraftRef.current.composerText === inFlight.composerText &&
      JSON.stringify(currentDraftRef.current.attachments) === JSON.stringify(inFlight.attachments)
    )
      clearComposerDraft()
    submittedDraftRef.current = null
    resetSend()
    onNotice(null)
  }, [chatId, payload.messages, onNotice, resetSend])
  useEffect(() => {
    if (!send.isError) return

    const inFlight = getInFlightComposerDraft(chatId)
    if (!inFlight?.clientIdempotencyKey) return

    const clientIdempotencyKey = inFlight.clientIdempotencyKey
    let cancelled = false
    let timeout: ReturnType<typeof setTimeout> | undefined
    let attempts = 0
    const reconcile = async () => {
      attempts += 1
      try {
        if (await chatMessageWasDelivered(chatId, clientIdempotencyKey)) {
          if (!cancelled) acknowledgeInFlightComposerDraft(chatId, clientIdempotencyKey)
          return
        }
      } catch (_deliveryStatusError) {
        // Keep retrying briefly: the status request can race the commit at the
        // end of a successful long-running streamed response.
      }

      if (!cancelled && attempts < 5) timeout = setTimeout(reconcile, 500 * attempts)
    }

    void reconcile()
    return () => {
      cancelled = true
      if (timeout) clearTimeout(timeout)
    }
  }, [chatId, payload.messages, send.isError])
  const runShellCommand = useMutation({
    mutationFn: (input: { command: string; composerText: string }) => createChatShellCommand(chatId, input.command),
    onSuccess: (record, input) => {
      rememberSubmittedPrompt(input.composerText)
      setShellCommand(record)
      clearComposerDraft()
      setHistoryMode(null)
      onNotice(null)
    },
    onError: (error) => {
      onNotice(errorMessage(error, t("shell_command_start_error")))
    }
  })
  const systemAction = useMutation<ChatPayloadUpdate | ChatCreatedPayload | ChatBranchPayload | ShareChatPayload, Error, ChatSystemAction>({
    mutationFn: (action) => {
      if (action.kind === "rename") return renameChat(appendSearch(payload.paths.app_rename_path, search), action.title)
      if (action.kind === "clear") return clearChatHistory(appendSearch(payload.paths.app_clear_path, search))
      if (action.kind === "new")
        return createChat({
          repositoryId: newChatForm ? newChatRepositoryId : payload.chat.repository ? String(payload.chat.repository.id) : "",
          text: "",
          chatProvider: selectedChatProvider || payload.chat.effective_chat_provider || payload.chat.chat_provider
        })
      if (action.kind === "pin") return updateChatPinned(chatId, action.pinned)
      if (action.kind === "branch") return branchChat(appendSearch(payload.paths.app_branch_path, search))
      if (action.kind === "share") return shareChat(appendSearch(payload.paths.app_share_path, search))
      throw new Error("Unsupported system action")
    },
    onSuccess: async (updated, action) => {
      if (action.kind === "new") {
        const created = updated as ChatCreatedPayload
        updateRecentChatCache(queryClient, created.chat, { prepend: true })
        refreshRecentChats(queryClient)
        navigate(withRoutePrefix(created.redirect_to, prefix))
        return
      }

      if (action.kind === "branch") {
        const branched = updated as ChatBranchPayload
        refreshRecentChats(queryClient)
        navigate(withRoutePrefix(branched.app_path, prefix))
        return
      }

      if (action.kind === "share") {
        await navigator.clipboard.writeText((updated as ShareChatPayload).share_url)
        setText("")
        onNotice(t("share_link_copied"))
        return
      }

      const chatPayload = mergeChatPayloadUpdate(queryClient, queryKey, updated as ChatPayloadUpdate)
      updateRecentChatCache(queryClient, chatPayload.chat)
      refreshRecentChats(queryClient)
      setText("")
      setClearConfirmationOpen(false)
      onNotice(action.kind === "pin" ? (action.pinned ? t("chat_pinned_notice") : t("chat_unpinned_notice")) : chatPayload.message || null)
    }
  })
  const systemCommandAction = useMutation<{ payload?: ChatPayload; notice: string; jobId?: string }, Error, ChatSystemCommandAction>({
    mutationFn: async (action) => {
      if (action.kind === "bookmark") {
        const updated = await createChatTopicBookmark(appendSearch(payload.paths.app_bookmarks_path, search), action.label)
        return { payload: updated, notice: t("bookmark_saved", { label: action.label }) }
      }

      if (action.kind === "discard") {
        const updated = await rejectChatProposal(appendSearch(action.path, search))
        return { notice: updated.message || t("proposal_discarded") }
      }

      if (action.kind === "job") {
        let endpoint: string
        let notice: string
        if (action.action === "cancel") {
          endpoint = "cancel"
          notice = t("job_cancelled_notice")
        } else if (action.action === "retry") {
          endpoint = "run_again"
          notice = t("job_retry_queued_notice")
        } else {
          endpoint = "approve"
          notice = t("job_approved_notice")
        }
        const path = `/api/v1/app/jobs/${encodeURIComponent(action.jobId)}/${endpoint}`
        if (action.action === "approve") {
          const detail = await fetchJobDetail(action.jobId)
          await postJobCommand(path, { expected_revision: detail.job.entity_revision })
        } else {
          await postJobCommand(path)
        }
        return { jobId: action.jobId, notice }
      }

      if (action.kind === "goal") {
        const chatId = payload.chat.id
        if (action.action === "pause") return { payload: await pauseChatGoal(chatId), notice: t("goal_paused_notice") }
        if (action.action === "resume") return { payload: await resumeChatGoal(chatId), notice: t("goal_resumed_notice") }
        if (action.action === "stop") return { payload: await stopChatGoal(chatId), notice: t("goal_stopped_notice") }
        if (action.action === "edit") return { payload: await patchChatGoal(chatId, { prompt: action.prompt || "" }), notice: t("goal_updated_notice") }
        return { payload: await upsertChatGoal(chatId, { prompt: action.prompt || "" }), notice: t("goal_updated_notice") }
      }

      const current = await fetchChatWhiteboardVersion(appendSearch(payload.paths.app_whiteboard_path, search))
      let result = await patchChatWhiteboard(appendSearch(payload.paths.app_whiteboard_path, search), {
        elements: [],
        appState: {},
        files: {},
        expected_version: current.version
      })
      if (result.status === 409) {
        result = await patchChatWhiteboard(appendSearch(payload.paths.app_whiteboard_path, search), {
          elements: [],
          appState: {},
          files: {},
          expected_version: result.payload.version
        })
      }
      if (result.status === 409) throw new ApiError(t("canvas_clear_conflict"), { status: 409 })
      queryClient.setQueryData(queryKey, (currentPayload: ChatPayload | undefined) =>
        currentPayload
          ? {
              ...currentPayload,
              whiteboard: {
                version: result.payload.version,
                elements: [],
                appState: {},
                files: {},
                loaded: true
              }
            }
          : currentPayload
      )
      return { notice: t("canvas_cleared") }
    },
    onSuccess: (result, action) => {
      if (result.payload) {
        mergeChatPayloadUpdate(queryClient, queryKey, result.payload)
        updateRecentChatCache(queryClient, result.payload.chat)
      }
      if (action.kind === "discard") {
        void queryClient.invalidateQueries({ queryKey: ["dashboard"] })
      }
      if (action.kind === "job" && result.jobId) {
        void queryClient.invalidateQueries({ queryKey: ["dashboard"] })
        void queryClient.invalidateQueries({ queryKey: ["jobs", result.jobId] })
      }
      const submittedDraft = submittedGoalDraftRef.current
      submittedGoalDraftRef.current = null
      if (action.kind === "goal" && submittedDraft) finishSubmittedDraft(submittedDraft, true)
      else clearComposerDraft()
      setPendingConfirmation(null)
      onNotice(result.notice)
    },
    onError: (error, action) => {
      const submittedDraft = submittedGoalDraftRef.current
      submittedGoalDraftRef.current = null
      if (action.kind === "goal" && submittedDraft) finishSubmittedDraft(submittedDraft, false)
      onNotice(errorMessage(error, t("command_failed")))
    }
  })
  const scheduleMessage = useMutation({
    mutationFn: (input: { fireAt: Date; body: string; source: ComposerDraftSnapshot | undefined }) =>
      scheduleChatMessage(payload.paths.app_scheduled_messages_path, {
        body: input.body,
        fireAt: input.fireAt.toISOString()
      }),
    onSuccess: (result, input) => {
      rememberSubmittedPrompt(input.body)
      if (currentDraftRef.current === input.source) {
        setText("")
        setHistoryMode(null)
        setPendingConfirmation(null)
      }
      setScheduleModal(null)
      onNotice(t("message_scheduled_for", { time: formatScheduledTime(new Date(result.fire_at)) }))
    },
    onError: (error) => {
      onNotice(errorMessage(error, t("schedule_message_error")))
    }
  })
  const stash = useMutation({
    mutationFn: (content?: string) => createScratchpadItem(chatId, content ?? text, attachments),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      setText("")
      setAttachments([])
      setAttachmentError(null)
    }
  })
  const canStashDraft = !hideScratchpadControls && (text.trim().length > 0 || attachments.length > 0)
  const mentionToken = text.match(/(?:^|\s)@([a-z0-9_-]*)$/i)
  const mentionQuery = mentionToken?.[1] ?? null
  const mentionables = useQuery({
    queryKey: ["chat-mentionables", chatId, mentionQuery],
    queryFn: () => fetchChatMentionables(chatId, mentionQuery || ""),
    enabled: mentionQuery != null && !send.isPending,
    staleTime: 15_000
  })
  const mentionOptions = mentionables.data?.mentionables ?? []
  const addMentionAgent = useMutation({
    mutationFn: (coworkerId: number) => addChatAgent(chatId, coworkerId),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["chat-mentionables", chatId] })
      void queryClient.invalidateQueries({ queryKey })
    },
    onError: (error) => onNotice(errorMessage(error, t("mention_add_error")))
  })
  const mentionPaletteOpen = mentionQuery != null && mentionOptions.length > 0 && pendingConfirmation == null
  useEffect(() => setActiveMentionIndex(0), [mentionQuery])
  const commandPaletteOpen =
    commandQuery != null &&
    matchingCommands.length > 0 &&
    !send.isPending &&
    !systemAction.isPending &&
    !systemCommandAction.isPending &&
    pendingConfirmation == null
  const suggestedNextStep = payload.chat.suggested_next_step || null
  const ghostSuggestion = text.length === 0 && !send.isPending && suggestedNextStep && suggestedNextStep !== dismissedSuggestion ? suggestedNextStep : null

  function submitMessage() {
    if (send.isPending || systemAction.isPending || systemCommandAction.isPending) return
    if (bangCommandModeActive) {
      submitShellCommand()
      return
    }
    if (walkthrough?.status === "ready") {
      // A walkthrough and ordinary attachments can't share one send: the
      // video goes to Gemini, the attachments to the chat agent — silently
      // splitting them (and leaking the images to the next message) is the
      // review finding. Block explicitly instead.
      if (attachments.length > 0) {
        setAttachmentError(t("walkthrough_no_other_attachments"))
        return
      }
      // Send commits the walkthrough: the video uploads with the typed text
      // riding along as the user's note; the analysis turn carries both.
      void uploadWalkthrough(text)
      return
    }
    // Any media makes the message sendable on its own — a bare attachment (or
    // walkthrough) IS the message, no text required.
    if (text.trim().length === 0 && attachments.length === 0) return
    const attachmentValidationError = attachmentValidationMessage(attachments)
    if (attachmentValidationError) {
      setAttachmentError(attachmentValidationError)
      return
    }
    const commandMatch = findSlashCommand(text, slashCommandContext)

    // If the command takes a job/epic ID but none was provided, open the picker.
    const pickerKind = commandMatch ? pickerKindForCommand(commandMatch.command.name) : null
    if (pickerKind && !commandMatch!.argsText.trim()) {
      const capturedMatch = commandMatch!
      setPickerMode({
        kind: pickerKind,
        filterByPr: capturedMatch.command.name === "/review",
        jobState: capturedMatch.command.name === "/approve" ? "implemented" : undefined,
        onSelect: (id) => {
          setPickerMode(null)
          handleCommandWithId(capturedMatch.command, id)
          textareaRef.current?.focus()
        }
      })
      return
    }

    if (commandMatch?.command.requiresConfirmation) {
      onNotice(null)
      setPendingConfirmation(confirmationForSlashCommand(commandMatch.command.name, text.trim()))
      return
    }

    if (commandMatch?.command.kind === "system") {
      onNotice(null)
      setPendingConfirmation(null)
      handleSystemSlashCommand(commandMatch)
      return
    }

    onNotice(null)
    sendComposerDraft(text)
  }

  // Backend enforces one `!` command in flight per chat session
  // (ChatShellCommandsController#create_command_if_idle!); this mirrors that
  // rule locally so a second submission never leaves the composer.
  function submitShellCommand() {
    if (shellCommandRunning || runShellCommand.isPending) {
      onNotice(t("shell_command_in_flight"))
      return
    }
    const command = bangCommandText(text)?.trim()
    if (!command) return

    onNotice(null)
    runShellCommand.mutate({ command, composerText: text })
  }

  function pickerKindForCommand(commandName: SlashCommand["name"]): "job" | "epic" | null {
    if (commandName === "/epic") return "epic"
    if (
      commandName === "/job" ||
      commandName === "/cancel" ||
      commandName === "/retry" ||
      commandName === "/feedback" ||
      commandName === "/review" ||
      commandName === "/approve" ||
      commandName === "/diff"
    )
      return "job"
    return null
  }

  function handleReviewWithId(jobId: string) {
    fetchJobDetail(jobId)
      .then((detail) => {
        const prUrl = detail.job.pr_url
        if (!prUrl) {
          onNotice(t("job_has_no_pull_request"))
          return
        }
        window.open(prUrl, "_blank", "noopener,noreferrer")
        setText("")
        onNotice(null)
      })
      .catch(() => {
        onNotice(t("job_load_error"))
      })
  }

  function handleCommandWithId(command: SlashCommand, id: string) {
    if (command.name === "/job") {
      navigate(withRoutePrefix(`/jobs/${id}`, prefix))
      setText("")
      return
    }
    if (command.name === "/epic") {
      navigate(withRoutePrefix(`/epics/${id}`, prefix))
      setText("")
      return
    }
    // /cancel, /retry, and /approve require confirmation — show the confirmation dialog.
    if (command.name === "/cancel" || command.name === "/retry" || command.name === "/approve") {
      onNotice(null)
      setPendingConfirmation(confirmationForSlashCommand(command.name, `${command.name} ${id}`))
      return
    }
    // /feedback is a skill command that also requires confirmation.
    if (command.name === "/feedback") {
      onNotice(null)
      setPendingConfirmation({ commandName: "/feedback", text: `/feedback ${id}` })
      return
    }
    if (command.name === "/review") {
      handleReviewWithId(id)
      return
    }
    if (command.name === "/diff") {
      sendComposerDraft(`/diff ${id}`)
    }
  }

  function jumpToPending() {
    const target = pendingProposals[jumpIndex % pendingProposals.length]
    if (!target) return

    document.getElementById(`chat_message_${target.id}`)?.scrollIntoView({ behavior: "smooth", block: "start" })
    setJumpIndex((index) => index + 1)
  }

  function loadEarlierPendingProposal() {
    if (canLoadEarlierMessages && onLoadEarlierMessages?.()) return

    document.querySelector<HTMLElement>('[data-testid="chat-message-stream"]')?.scrollTo({ behavior: "smooth", top: 0 })
  }

  function handleSystemSlashCommand(commandMatch: SlashCommandMatch) {
    const command = commandMatch.command
    const argsText = commandMatch.argsText
    if (command.name === "/rename") {
      if (!argsText) {
        onNotice(t("usage_rename"))
        return
      }

      systemAction.mutate({ kind: "rename", title: argsText })
      return
    }

    if (command.name === "/clear") {
      setText("")
      setClearConfirmationOpen(true)
      onNotice(null)
      return
    }

    if (command.name === "/new") {
      systemAction.mutate({ kind: "new" })
      return
    }

    if (command.name === "/branch") {
      setText("")
      onNotice(t("branching_chat"))
      systemAction.mutate({ kind: "branch" })
      return
    }

    if (command.name === "/bookmarks") {
      commandHandlers.openBookmarks()
      setText("")
      onNotice(null)
      return
    }

    if (command.name === "/settings") {
      commandHandlers.openSettings()
      setText("")
      onNotice(null)
      return
    }

    if (command.name === "/jobs") {
      const path = argsText ? `/jobs?q=${encodeURIComponent(argsText)}` : "/jobs"
      navigate(withRoutePrefix(path, prefix))
      setText("")
      return
    }

    if (command.name === "/job") {
      const id = numericArg(argsText)
      if (!id) {
        onNotice(t("usage_job"))
        return
      }

      navigate(withRoutePrefix(`/jobs/${id}`, prefix))
      setText("")
      return
    }

    if (command.name === "/epic") {
      const id = numericArg(argsText)
      if (!id) {
        onNotice(t("usage_epic"))
        return
      }

      navigate(withRoutePrefix(`/epics/${id}`, prefix))
      setText("")
      return
    }

    if (command.name === "/prs") {
      if (!payload.chat.repository) {
        onNotice(t("attach_repository_for_pull_requests"))
        return
      }

      navigate(withRoutePrefix(`/repositories/${payload.chat.repository.id}`, prefix))
      setText("")
      return
    }

    if (command.name === "/issues") {
      if (!payload.chat.repository) {
        onNotice(t("attach_repository_for_issues"))
        return
      }

      navigate(withRoutePrefix(`/repositories/${payload.chat.repository.id}/plugin/issues?folder=open`, prefix))
      setText("")
      return
    }

    if (command.name === "/queue") {
      navigate(withRoutePrefix("/admin/queue", prefix))
      setText("")
      return
    }

    if (command.name === "/spend") {
      navigate(withRoutePrefix("/insights/spending", prefix))
      setText("")
      return
    }

    if (command.name === "/proposals") {
      if (!scrollToLastProposalCard()) onNotice(t("no_proposal_cards"))
      setText("")
      return
    }

    if (command.name === "/bookmark") {
      if (!argsText) {
        onNotice(t("usage_bookmark"))
        return
      }

      systemCommandAction.mutate({ kind: "bookmark", label: argsText })
      return
    }

    if (command.name === "/discard") {
      const proposal = findProposalBySlug(payload, argsText)
      if (!proposal) {
        onNotice(t("proposal_not_found", { slug: argsText }))
        return
      }

      systemCommandAction.mutate({ kind: "discard", path: proposal.app_reject_path })
      return
    }

    if (command.name === "/cancel" || command.name === "/retry" || command.name === "/approve") {
      const id = numericArg(argsText)
      if (!id) {
        onNotice(t("usage_command_id", { command: command.name }))
        return
      }

      let action: "cancel" | "retry" | "approve"
      if (command.name === "/cancel") action = "cancel"
      else if (command.name === "/retry") action = "retry"
      else action = "approve"
      systemCommandAction.mutate({ kind: "job", action, jobId: id })
      return
    }

    if (command.name === "/review") {
      const id = numericArg(argsText)
      if (!id) {
        onNotice(t("usage_review"))
        return
      }

      handleReviewWithId(id)
      return
    }

    if (command.name === "/copy") {
      const lastAssistantMessage = lastAssistantRenderedMessage(payload.messages)
      if (!lastAssistantMessage) {
        onNotice(t("no_assistant_response_to_copy"))
        return
      }

      void navigator.clipboard.writeText(lastAssistantMessage.text)
      setText("")
      onNotice(t("copied_to_clipboard"))
      return
    }

    if (command.name === "/search") {
      const path = argsText ? `/chats/search?q=${encodeURIComponent(argsText)}` : "/chats/search"
      navigate(withRoutePrefix(path, prefix))
      setText("")
      onNotice(null)
      return
    }

    if (command.name === "/report") {
      const transcriptAttachment = chatTranscriptBugReportAttachment(payload.messages, t)
      bugReportTrigger.openBugReport({
        optionalAttachments: transcriptAttachment ? [transcriptAttachment] : []
      })
      setText("")
      onNotice(null)
      return
    }

    if (command.name === "/pin") {
      systemAction.mutate({ kind: "pin", pinned: !payload.chat.pinned })
      return
    }

    if (command.name === "/share") {
      systemAction.mutate({ kind: "share" })
      return
    }

    if (command.name === "/schedule") {
      const parsed = parseScheduleCommandArgs(argsText)
      if (parsed) {
        scheduleMessage.mutate({ ...parsed, source: currentDraft })
      } else {
        setScheduleModal(prefillScheduleModal(argsText))
        setText("")
        onNotice(null)
      }
      return
    }

    if (command.name === "/goal") {
      const parsed = parseGoalCommandArgs(argsText)
      if (!parsed) {
        onNotice(t("goal_command_usage"))
        return
      }

      const draft = composerDraftSnapshot()
      submittedGoalDraftRef.current = draft
      setInFlightComposerDraft(chatId, draft)
      clearComposerDraft()
      systemCommandAction.mutate(parsed)
      return
    }

    if (command.name === "/loop") {
      const trimmed = argsText.trim()
      const control = /^(pause|resume|stop)$/i.test(trimmed)
      const start = /^(?:(?:\d+)[mhd]\s+)?\S[\s\S]*$/i.test(trimmed)
      const intervalWithoutPrompt = /^\d+[mhd]$/i.test(trimmed)
      if (!control && (!start || intervalWithoutPrompt)) {
        onNotice(t("loop_command_usage"))
        return
      }
      const interval = trimmed.match(/^(\d+)([mhd])(?:\s|$)/i)
      if (interval && Number(interval[1]) === 0) {
        onNotice(t("loop_interval_minimum"))
        return
      }
      sendComposerDraft(`/loop ${trimmed}`, `/loop ${trimmed}`)
      return
    }

    if (command.name === "/scratch") {
      if (argsText) {
        stash.mutate(argsText, { onSuccess: () => onNotice(t("stashed_to_scratchpad")) })
      } else {
        setScratchpadOpen(true)
        setText("")
        onNotice(null)
      }
      return
    }

    setText("")
  }

  function parseGoalCommandArgs(argsText: string): ChatSystemCommandAction | null {
    const trimmed = argsText.trim()
    if (!trimmed) return payload.active_goal || payload.chat.active_goal ? { kind: "goal", action: "resume" } : null

    const [first, ...rest] = trimmed.split(/\s+/)
    const action = first.toLowerCase()
    if (rest.length === 0 && (action === "pause" || action === "resume" || action === "stop")) return { kind: "goal", action }
    if (action === "edit") {
      const prompt = rest.join(" ").trim()
      return prompt ? { kind: "goal", action: "edit", prompt } : null
    }

    return { kind: "goal", action: "start", prompt: trimmed }
  }

  function confirmPendingSlashCommand() {
    if (!pendingConfirmation || send.isPending || systemCommandAction.isPending) return

    onNotice(null)
    const commandMatch = findSlashCommand(pendingConfirmation.text, slashCommandContext)
    if (commandMatch?.command.kind === "system") {
      handleSystemSlashCommand(commandMatch)
      return
    }

    sendComposerDraft(pendingConfirmation.text, pendingConfirmation.text)
  }

  function cancelPendingSlashCommand() {
    setPendingConfirmation(null)
    textareaRef.current?.focus()
  }

  function attachmentValidationMessage(nextAttachments: ChatComposeAttachment[]) {
    if (nextAttachments.length > CHAT_ATTACHMENT_MAX_COUNT) {
      return t("attachments_count_error", { count: CHAT_ATTACHMENT_MAX_COUNT })
    }
    const unsupported = nextAttachments.find((attachment) => !chatAttachmentTypeAllowed(attachment.name, attachment.mimeType))
    if (unsupported) {
      return t("attachment_unsupported_type", { name: unsupported.name })
    }

    if (nextAttachments.some((attachment) => attachment.size > CHAT_ATTACHMENT_MAX_BYTES)) {
      return t("attachment_size_error")
    }

    const totalBytes = nextAttachments.reduce((sum, attachment) => sum + attachment.size, 0)
    if (totalBytes > CHAT_ATTACHMENT_TOTAL_MAX_BYTES) {
      return t("attachments_total_size_error")
    }

    return null
  }

  // Route an incoming video (drag, picker, or a finished recording) into the
  // walkthrough draft: gate on Gemini config, duration, and size — gently,
  // with specific copy, before any bytes move.
  //
  // `knownDuration` comes from the recorder's own clock (measureVideoDuration
  // returns null for MediaRecorder webm, whose metadata duration is Infinity),
  // so recorded videos still trip the ≥12-min low-resolution gate.
  // `assumeConfigured` is set by the post-setup handoff: the calling render's
  // payload.gemini_configured is still stale (the refetch hasn't landed), but
  // the key was just saved — re-checking it would loop the setup sheet.
  async function intakeWalkthroughVideo(file: File, options: { knownDuration?: number | null; assumeConfigured?: boolean; nativeIntakeId?: string } = {}) {
    // Every video intake path (drag-in, file picker, recorder) funnels
    // through here, so one check gates them all.
    if (!walkthroughsEnabled) {
      setAttachmentError(t("walkthrough_disabled"))
      return "rejected" as const
    }
    if (!options.assumeConfigured && !payload.gemini_configured) {
      pendingVideoRef.current = { file, nativeIntakeId: options.nativeIntakeId }
      setGeminiSheetOpen(true)
      return "retry" as const
    }

    // Never clobber an in-flight walkthrough: replacing during upload would
    // orphan the running XHR, and during analysis would lose the server row.
    // Only a settled draft (ready/failed) is replaceable.
    if (walkthrough && (walkthrough.status === "uploading" || walkthrough.status === "analyzing")) {
      setAttachmentError(t("walkthrough_one_at_a_time"))
      return "retry" as const
    }

    if (file.size > MAX_WALKTHROUGH_BYTES) {
      setAttachmentError(t("walkthrough_too_large"))
      return "rejected" as const
    }

    const durationSeconds = options.knownDuration ?? (await trackMedia(measureVideoDuration(file)))
    if (durationSeconds && durationSeconds > MAX_WALKTHROUGH_DURATION_SECONDS) {
      setAttachmentError(t("walkthrough_too_long", { limit: formatClock(MAX_WALKTHROUGH_DURATION_SECONDS), actual: formatClock(durationSeconds) }))
      return "rejected" as const
    }

    setAttachmentError(null)
    walkthroughKeyRef.current += 1
    setWalkthrough({
      key: walkthroughKeyRef.current,
      file,
      filename: file.name || "walkthrough.webm",
      durationSeconds,
      status: "ready",
      percent: 0,
      nativeIntakeId: options.nativeIntakeId
    })
    return "accepted" as const
  }

  const recorder = useWalkthroughRecorder({
    onFinished: ({ blob, mimeType, durationSeconds }) => {
      const extension = mimeType.includes("mp4") ? "mp4" : "webm"
      const file = new File([blob], `walkthrough-${new Date().toISOString().slice(0, 19).replaceAll(":", "-")}.${extension}`, { type: mimeType })
      // Pass the recorder's measured duration — the webm blob can't be
      // re-measured, so this is the only reliable source for the gate.
      void intakeWalkthroughVideo(file, { knownDuration: durationSeconds })
    }
  })
  const recorderError = recorder.state.phase === "error" ? recorder.state.message : null

  useEffect(() => {
    if (recorderError) setAttachmentError(recorderError)
  }, [recorderError])

  function startWalkthroughRecording() {
    setAttachmentPopoverOpen(false)
    if (!walkthroughsEnabled) {
      setAttachmentError(t("walkthrough_disabled"))
      return
    }
    if (!payload.gemini_configured) {
      setGeminiSheetOpen(true)
      return
    }
    setAttachmentError(null)
    void recorder.start()
  }

  function startNativeScreencast() {
    setAttachmentPopoverOpen(false)
    setNativeScreencastRecording(true)
    void requestNativeCapture("screencast")
      .then((result) => {
        if (result === "selected") window.dispatchEvent(new CustomEvent("syrus:native-intake-ready"))
      })
      .catch(() => setAttachmentError(t("attachment_read_error")))
      .finally(() => setNativeScreencastRecording(false))
  }

  // In the desktop shell, drive the FLOATING recording HUD (a separate
  // always-on-top, draggable window) so the controls live outside the Syrus
  // window and stay reachable while the user demonstrates another app. Returns
  // false in a plain browser, where the in-page WalkthroughRecorderHUD is used.
  const recording = recorder.state.phase === "recording"
  const recorderMicLive = recorder.state.phase === "recording" ? recorder.state.micLive : true
  // Hint text depends on the live annotation mode: HOLD (native hook) reads
  // "Hold ⌃ to draw", TAP (fallback) reads "⌘⇧A to draw" — and when hold
  // failed only for the macOS Accessibility permission, the idle hint nudges
  // the user to grant it (the tap shortcut keeps working meanwhile).
  const annotationIdleKind = annotationIdleHintKind(recorder.annotationHold, recorder.annotationReason)
  const annotationHintIdle =
    annotationIdleKind === "hold"
      ? t("walkthrough_annotate_hold_hint", { key: annotationHoldLabel() })
      : annotationIdleKind === "accessibility"
        ? t("walkthrough_annotate_accessibility_hint", { shortcut: annotationShortcutLabel() })
        : t("walkthrough_annotate_hint", { shortcut: annotationShortcutLabel() })
  const annotationHintDrawing = recorder.annotationHold
    ? t("walkthrough_annotate_hold_drawing", { key: annotationHoldLabel() })
    : t("walkthrough_annotate_drawing")
  const nativeRecorderHud = useNativeRecorderHud({
    recording,
    state: {
      clock: formatClock(recorder.elapsed),
      remaining: t("walkthrough_remaining", { clock: formatClock(Math.max(0, MAX_WALKTHROUGH_DURATION_SECONDS - recorder.elapsed)) }),
      remainingWarn: recorder.elapsed >= RECORDER_WARNING_SECONDS,
      noMic: recorderMicLive ? undefined : t("walkthrough_no_mic"),
      hint: recorder.annotationAvailable ? (recorder.drawing ? annotationHintDrawing : annotationHintIdle) : undefined,
      drawing: recorder.drawing,
      stopLabel: t("walkthrough_stop"),
      discardLabel: t("walkthrough_discard"),
      penLabel: t("walkthrough_hud_pen")
    },
    onStop: () => recorder.stop(),
    onDiscard: () => recorder.stop({ discard: true })
  })

  // Analysis progress arrives over AppUserChannel (video_walkthrough.* app
  // events re-dispatched as a DOM event by applyAppEvent).
  useEffect(() => {
    function onWalkthroughEvent(event: Event) {
      const detail = (event as CustomEvent<{ id: number; state: string; error_message: string | null; chat_session_id: number }>).detail
      if (!detail || detail.chat_session_id !== payload.chat.id) return

      // A walkthrough finishing frees the composer — clear any lingering
      // walkthrough-scoped error (e.g. a one-at-a-time rejection) so it can't
      // keep the send button disabled for the next ordinary message.
      if (detail.state === "analyzed") setAttachmentError(null)

      // A terminal state changes the chat payload's video_walkthroughs list
      // (which powers the Media panel); the app-event only carries the walkthrough
      // id/state, so refetch the payload to refresh the panel + the delivered turn.
      if (detail.state === "analyzed" || detail.state === "failed") {
        void queryClient.invalidateQueries({ queryKey })
      }

      setWalkthrough((current) => {
        if (!current || current.id == null || current.id !== detail.id) return current
        if (detail.state === "analyzed") {
          onNotice(t("walkthrough_analyzed"))
          return null // its turn appears in the thread
        }
        if (detail.state === "failed") {
          return { ...current, status: "failed", error: detail.error_message || t("walkthrough_failed_generic") }
        }
        return { ...current, status: "analyzing" }
      })
    }

    window.addEventListener("syrus:video-walkthrough", onWalkthroughEvent)
    return () => window.removeEventListener("syrus:video-walkthrough", onWalkthroughEvent)
  }, [payload.chat.id, onNotice, t, queryClient, queryKey])

  // The media gallery's "Attach to message" action (WorkspacePanels.tsx)
  // fetches and persists the image straight into attachmentDraftStore.ts via
  // attachMediaLibraryImage.ts, then dispatches this event so an
  // already-mounted Compose for the same chat re-syncs its `attachments`
  // state from the store. Compose doesn't do the fetching itself: on the
  // mobile single-pane layout the Media tab and the composer are mutually
  // exclusive (see Chat.tsx's activeMobileTab branch), so there may be no
  // mounted Compose to receive an event at all -- the store write is what
  // actually matters, and this listener is just how an already-mounted
  // instance notices it happened without polling.
  useEffect(() => {
    function onDraftAttachmentsChanged(event: Event) {
      const detail = (event as CustomEvent<ChatDraftAttachmentsChangedDetail>).detail
      if (!detail || detail.chatId !== chatId) return
      setAttachments(getDraftAttachments(chatId))
    }

    window.addEventListener(CHAT_DRAFT_ATTACHMENTS_CHANGED_EVENT, onDraftAttachmentsChanged)
    return () => window.removeEventListener(CHAT_DRAFT_ATTACHMENTS_CHANGED_EVENT, onDraftAttachmentsChanged)
  }, [chatId])

  useEffect(() => {
    function onComposerDraftRestored(event: Event) {
      const detail = (event as CustomEvent<{ chatId: string }>).detail
      if (!detail || detail.chatId !== chatId) return

      let restoredText = ""
      try {
        restoredText = window.localStorage.getItem(CHAT_DRAFT_KEY_PREFIX + chatId) || ""
      } catch (_error) {
        // Local storage can be unavailable in hardened browser modes.
      }
      restoreComposerDraft({ composerText: restoredText, attachments: getDraftAttachments(chatId) })
    }

    window.addEventListener(CHAT_COMPOSER_DRAFT_RESTORED_EVENT, onComposerDraftRestored)
    return () => window.removeEventListener(CHAT_COMPOSER_DRAFT_RESTORED_EVENT, onComposerDraftRestored)
  }, [chatId])

  async function uploadWalkthrough(note: string) {
    if (!walkthrough || walkthrough.status !== "ready") return

    // Every state update from here on is keyed to THIS draft — if the user
    // replaces the walkthrough (only possible once it's back to a settled
    // state), a late resolution from the old upload can't corrupt the new one.
    const activeKey = walkthrough.key
    const keyed = (updater: (current: WalkthroughDraft) => WalkthroughDraft | null) =>
      setWalkthrough((current) => (current && current.key === activeKey ? updater(current) : current))

    // Clear the composer at the START of the upload, not after it resolves:
    // the text has been captured as the note, so leaving it lets a second
    // Enter double-send it and destroys a draft typed during the upload.
    setText("")
    try {
      window.localStorage.removeItem(CHAT_DRAFT_KEY_PREFIX + chatId)
    } catch (_error) {
      // Local storage can be unavailable in hardened browser modes.
    }

    keyed((current) => ({ ...current, status: "uploading", percent: 0 }))
    try {
      const { video_walkthrough } = await uploadVideoWalkthrough({
        chatSessionId: payload.chat.id,
        file: walkthrough.file,
        filename: walkthrough.filename,
        durationSeconds: walkthrough.durationSeconds,
        note: note.trim() || undefined,
        onProgress: (percent) => {
          keyed((current) => (current.status === "uploading" ? { ...current, percent } : current))
        }
      })
      keyed((current) => ({ ...current, status: "analyzing", id: video_walkthrough.id }))
      if (walkthrough.nativeIntakeId) void acknowledgeNativeIntake(walkthrough.nativeIntakeId)
    } catch (error) {
      const message = error instanceof Error ? error.message : t("walkthrough_failed_generic")
      keyed((current) => ({ ...current, status: "failed", error: message }))
    }
  }

  function retryWalkthroughAnalysis() {
    const retryPath = payload.paths.app_video_walkthrough_retry_path
    if (!walkthrough?.id || !retryPath) return
    setWalkthrough((current) => (current ? { ...current, status: "analyzing", error: undefined } : current))
    retryVideoWalkthrough(retryPath, walkthrough.id).catch((error: unknown) => {
      const message = error instanceof Error ? error.message : t("walkthrough_failed_generic")
      setWalkthrough((current) => (current ? { ...current, status: "failed", error: message } : current))
    })
  }

  // Paste-to-attach, ChatGPT/Claude style: an image (or any file) on the
  // clipboard becomes a composer attachment through the SAME funnel as the
  // picker and drag-in — inheriting size validation, the walkthrough video
  // split, and the one-at-a-time guard. Plain text pastes fall through to the
  // browser's default insert.
  function handlePaste(event: ReactClipboardEvent<HTMLTextAreaElement>) {
    const clipboard = event.clipboardData
    if (!clipboard) return

    let files = Array.from(clipboard.files || [])
    if (files.length === 0) {
      // Safari sometimes exposes pasted images only through items[].
      files = Array.from(clipboard.items || [])
        .filter((entry) => entry.kind === "file")
        .map((entry) => entry.getAsFile())
        .filter((file): file is File => file != null)
    }
    if (files.length === 0) return

    event.preventDefault()
    handleAttachmentChange(files)
  }

  function handleAttachmentChange(files: FileList | File[] | null) {
    let selectedFiles = Array.from(files || [])
    if (fileInputRef.current) fileInputRef.current.value = ""
    if (selectedFiles.length === 0) return

    // Videos take the walkthrough path (real upload + Gemini analysis) —
    // never the base64 message-attachment path.
    const video = walkthroughsEnabled ? selectedFiles.find(isWalkthroughVideoFile) : undefined
    if (video) {
      void intakeWalkthroughVideo(video)
      selectedFiles = selectedFiles.filter((file) => !isWalkthroughVideoFile(file))
      if (selectedFiles.length === 0) return
    }

    const nextAttachments = [
      ...attachments,
      ...selectedFiles.map((file, index) => ({
        id: -(index + 1),
        name: file.name,
        mimeType: file.type || "application/octet-stream",
        url: "",
        size: file.size
      }))
    ]
    const validationError = attachmentValidationMessage(nextAttachments)
    if (validationError) {
      setAttachmentError(validationError)
      return
    }

    void trackMedia(
      Promise.all(selectedFiles.map((file) => uploadChatAttachment(chatId, file)))
        .then((uploaded) => {
          const newAttachments = uploaded.map((attachment) => ({
            id: attachment.id,
            name: attachment.name,
            mimeType: attachment.mime_type,
            size: attachment.size,
            url: attachment.url
          }))
          setAttachments((current) => [...current, ...newAttachments])
          setAttachmentError(null)
        })
        .catch(() => setAttachmentError(t("attachment_read_error")))
    )
  }

  function handleDragOver(event: DragEvent<HTMLFormElement>) {
    event.preventDefault()
    event.stopPropagation()
  }

  function handleDragEnter(event: DragEvent<HTMLFormElement>) {
    event.preventDefault()
    event.stopPropagation()
    setIsDragOver(true)
  }

  function handleDragLeave(event: DragEvent<HTMLFormElement>) {
    event.preventDefault()
    event.stopPropagation()
    if (event.currentTarget.contains(event.relatedTarget as Node | null)) return

    setIsDragOver(false)
  }

  function handleDrop(event: DragEvent<HTMLFormElement>) {
    event.preventDefault()
    event.stopPropagation()
    setIsDragOver(false)
    if (event.dataTransfer.files.length === 0) return

    handleAttachmentChange(event.dataTransfer.files)
  }

  function removeAttachment(index: number) {
    setAttachments((current) => current.filter((_, attachmentIndex) => attachmentIndex !== index))
    setAnnotatingIndex((current) => {
      if (current == null) return current
      if (current === index) return null
      return current > index ? current - 1 : current
    })
    setAttachmentError(null)
    setAnnotationError(null)
  }

  function replaceAnnotatedAttachment(attachment: ChatComposeAttachment, blob: Blob, shapes: NonNullable<ChatComposeAttachment["shapes"]>) {
    // Replacement errors render in the composer, so release the modal backdrop
    // before validation or upload can surface one.
    setAnnotatingIndex(null)
    const retry = () => {
      setAnnotationError(null)
      replaceAnnotatedAttachment(attachment, blob, shapes)
    }
    const validationError = attachmentValidationMessage(
      attachments.map((item) => (item.id === attachment.id ? { ...item, mimeType: "image/png", size: blob.size } : item))
    )
    if (validationError) {
      setAnnotationError({ message: validationError, retry })
      return
    }

    void trackMedia(
      uploadChatAttachment(chatId, new File([blob], attachment.name, { type: "image/png" }))
        .then((uploaded) => {
          setAttachments((current) =>
            current.map((item) =>
              item.id === attachment.id
                ? { id: uploaded.id, name: uploaded.name, mimeType: uploaded.mime_type, size: uploaded.size, url: uploaded.url, shapes }
                : item
            )
          )
          setAnnotationError(null)
          setAnnotatingIndex(null)
        })
        .catch((error: unknown) => {
          reportHandledError(error, {
            surface: "chat_composer",
            operation: "replace_attachment",
            stage: "upload",
            recoverability: "retryable",
            diagnostics: { mime_category: "image", byte_size_bucket: byteSizeBucket(blob.size) }
          })
          setAnnotationError({ message: t("annotation_replace_error"), retry })
        })
    )
  }

  function openAttachmentFilePicker() {
    setAttachmentPopoverOpen(false)
    fileInputRef.current?.click()
  }

  async function openNativeCapture(source: NativeCaptureSource) {
    setAttachmentPopoverOpen(false)
    try {
      const result = await trackMedia(requestNativeCapture(source))
      if (result === "selected") window.dispatchEvent(new CustomEvent("syrus:native-intake-ready"))
    } catch (error) {
      const code = String(error)
      setAttachmentError(
        code.includes("permission_denied")
          ? t("native_capture_permission_error")
          : code.includes("policy_rejected")
            ? t("native_capture_policy_error")
            : t("native_capture_error")
      )
    }
  }

  function focusAttachmentPopoverItem(direction: 1 | -1) {
    const popover = attachmentPopoverRef.current
    if (!popover) return

    const focusable = Array.from(
      popover.querySelectorAll<HTMLElement>("button:not(:disabled), input:not(:disabled), select:not(:disabled), [tabindex]:not([tabindex='-1'])")
    ).filter((element) => element.offsetParent !== null || element === document.activeElement)
    if (focusable.length === 0) return

    const activeIndex = focusable.indexOf(document.activeElement as HTMLElement)
    const nextIndex = activeIndex === -1 ? 0 : (activeIndex + direction + focusable.length) % focusable.length
    focusable[nextIndex]?.focus()
  }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    submitMessage()
  }

  function handleAttachmentPopoverKeyDown(event: KeyboardEvent<HTMLDivElement>) {
    if (event.key === "Escape") {
      event.preventDefault()
      setAttachmentPopoverOpen(false)
      addAttachmentButtonRef.current?.focus()
      return
    }

    if (event.key === "ArrowDown") {
      event.preventDefault()
      focusAttachmentPopoverItem(1)
      return
    }

    if (event.key === "ArrowUp") {
      event.preventDefault()
      focusAttachmentPopoverItem(-1)
    }
  }

  function acceptGhostSuggestion(suggestion: string) {
    updateText(suggestion)
    const textarea = textareaRef.current
    if (!textarea) return

    window.requestAnimationFrame(() => {
      textarea.focus()
      textarea.setSelectionRange(suggestion.length, suggestion.length)
    })
  }

  function focusComposerFromGhostSuggestion(event: ReactMouseEvent<HTMLSpanElement>) {
    event.preventDefault()
    textareaRef.current?.focus()
  }

  function handleKeyDown(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (mentionPaletteOpen && (event.key === "Tab" || event.key === "Enter")) {
      event.preventDefault()
      void selectMention(mentionOptions[activeMentionIndex] || mentionOptions[0])
      return
    }
    if (mentionPaletteOpen && event.key === "ArrowDown") {
      event.preventDefault()
      setActiveMentionIndex((current) => (current + 1) % mentionOptions.length)
      return
    }
    if (mentionPaletteOpen && event.key === "ArrowUp") {
      event.preventDefault()
      setActiveMentionIndex((current) => (current - 1 + mentionOptions.length) % mentionOptions.length)
      return
    }
    if (mentionPaletteOpen && event.key === "Escape") {
      event.preventDefault()
      updateText(text.slice(0, mentionToken?.index == null ? text.length : mentionToken.index + (mentionToken[0].startsWith(" ") ? 1 : 0)))
      return
    }

    // Only plain Tab (never Shift+Tab or a modifier chord) accepts the
    // ghost suggestion, and only while the focused composer is empty
    // with the ghost rendered (both implied by `ghostSuggestion` on
    // this textarea's own handler). A suggestion that appeared within
    // the grace period does not intercept — the user was mid-Tab
    // navigation, so the keystroke keeps its default focus behavior.
    if (ghostSuggestion && event.key === "Tab" && !event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey) {
      if (Date.now() - suggestionShownAtRef.current < GHOST_SUGGESTION_TAB_GRACE_MS) return

      event.preventDefault()
      acceptGhostSuggestion(ghostSuggestion)
      return
    }

    if (ghostSuggestion && event.key === "Escape") {
      event.preventDefault()
      setDismissedSuggestion(ghostSuggestion)
      return
    }

    if (commandPaletteOpen && (event.key === "Tab" || event.key === "Enter")) {
      event.preventDefault()
      completeSlashCommand(matchingCommands[activeCommandIndex] || matchingCommands[0])
      return
    }

    if (commandPaletteOpen && event.key === "ArrowDown") {
      event.preventDefault()
      setActiveCommandIndex((current) => (current + 1) % matchingCommands.length)
      return
    }

    if (commandPaletteOpen && event.key === "ArrowUp") {
      event.preventDefault()
      setActiveCommandIndex((current) => (current - 1 + matchingCommands.length) % matchingCommands.length)
      return
    }

    if (commandPaletteOpen && event.key === "Escape") {
      event.preventDefault()
      setText("")
      return
    }

    if ((event.key === "ArrowUp" || event.key === "ArrowDown") && shouldHandleComposerHistoryKey(event)) {
      event.preventDefault()
      navigateComposerHistory(event.key === "ArrowUp" ? -1 : 1)
      return
    }

    if (event.key === "Tab" && !event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey && canStashDraft && attachmentError == null) {
      event.preventDefault()
      stash.mutate(undefined)
      return
    }

    if (!submitWithEnter || event.key !== "Enter" || event.shiftKey || event.nativeEvent.isComposing) return

    event.preventDefault()
    submitMessage()
  }

  function completeSlashCommand(command: SlashCommand) {
    const leadingWhitespace = text.match(/^\s*/)?.[0] || ""
    setText(`${leadingWhitespace}${command.name} `)
    setPendingConfirmation(null)
  }

  function insertMention(mentionable: ChatMentionable) {
    if (!mentionToken || mentionToken.index == null) return
    const leadingSpace = mentionToken[0].startsWith(" ") ? " " : ""
    const start = mentionToken.index
    const nextText = `${text.slice(0, start)}${leadingSpace}@${mentionable.handle} `
    updateText(nextText)
    setActiveMentionIndex(0)
    window.requestAnimationFrame(() => {
      textareaRef.current?.focus()
      textareaRef.current?.setSelectionRange(nextText.length, nextText.length)
    })
  }

  async function selectMention(mentionable: ChatMentionable | undefined) {
    if (!mentionable) return
    if (mentionable.add_to_chat && typeof mentionable.id === "number") {
      try {
        await addMentionAgent.mutateAsync(mentionable.id)
      } catch (_error) {
        return
      }
    }
    insertMention(mentionable)
  }

  function updateText(nextText: string) {
    if (historyMode && nextText !== text) setHistoryMode(null)
    currentDraftRef.current = { ...currentDraftRef.current, composerText: nextText }
    setText(nextText)
    if (pendingConfirmation && nextText.trim() !== pendingConfirmation.text) {
      setPendingConfirmation(null)
    }
  }

  function shouldHandleComposerHistoryKey(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey || event.nativeEvent.isComposing) return false
    if (composerHistory.length === 0) return false

    const textarea = event.currentTarget
    if (event.key === "ArrowUp") return text.length === 0 || caretIsOnFirstLine(textarea)
    if (event.key === "ArrowDown") return historyMode != null && caretIsOnLastLine(textarea)
    return false
  }

  function navigateComposerHistory(direction: -1 | 1) {
    if (composerHistory.length === 0) return

    if (direction < 0) {
      const nextIndex = historyMode ? Math.max(0, historyMode.index - 1) : composerHistory.length - 1
      const draft = historyMode?.draft ?? text
      setHistoryMode({ draft, index: nextIndex })
      replaceTextFromHistory(composerHistory[nextIndex] || "")
      return
    }

    if (!historyMode) return
    const nextIndex = historyMode.index + 1
    if (nextIndex >= composerHistory.length) {
      const draft = historyMode.draft
      setHistoryMode(null)
      replaceTextFromHistory(draft)
      return
    }

    setHistoryMode({ ...historyMode, index: nextIndex })
    replaceTextFromHistory(composerHistory[nextIndex] || "")
  }

  function replaceTextFromHistory(nextText: string) {
    setText(nextText)
    setPendingConfirmation(null)
    moveTextareaCaretToEnd(nextText)
  }

  function moveTextareaCaretToEnd(nextText: string) {
    window.requestAnimationFrame(() => {
      textareaRef.current?.setSelectionRange(nextText.length, nextText.length)
    })
  }

  function applyDictationTranscript(spokenText: string, final: boolean) {
    const transcript = spokenText.trim()
    const existingRange = dictationRangeRef.current
    let nextCursor: number | null = null
    if (existingRange) {
      nextCursor = existingRange.start + transcript.length
      dictationRangeRef.current = final ? null : { start: existingRange.start, end: nextCursor }
    }

    setText((current) => {
      let range = existingRange
      if (!range) {
        const textarea = textareaRef.current
        const start = textarea?.selectionStart ?? current.length
        const end = textarea?.selectionEnd ?? start
        const prefix = start > 0 && !/\s$/.test(current.slice(0, start)) && transcript ? " " : ""
        const suffix = end < current.length && !/^\s/.test(current.slice(end)) && transcript ? " " : ""
        range = { start, end }
        const inserted = `${prefix}${transcript}${suffix}`
        nextCursor = start + inserted.length
        dictationRangeRef.current = final
          ? null
          : {
              start: start + prefix.length,
              end: start + prefix.length + transcript.length
            }
        return `${current.slice(0, start)}${inserted}${current.slice(end)}`
      }

      return `${current.slice(0, range.start)}${transcript}${current.slice(range.end)}`
    })
    if (pendingConfirmation) setPendingConfirmation(null)
    window.requestAnimationFrame(() => {
      textareaRef.current?.focus()
      if (nextCursor != null) textareaRef.current?.setSelectionRange(nextCursor, nextCursor)
    })
  }

  useEffect(() => {
    setActiveCommandIndex(0)
  }, [commandQuery])

  useEffect(() => {
    if (activeCommandIndex >= matchingCommands.length) setActiveCommandIndex(0)
  }, [activeCommandIndex, matchingCommands.length])

  useEffect(() => {
    setJumpIndex(0)
  }, [pendingProposals.length])

  useEffect(() => {
    if (autoFocus) textareaRef.current?.focus()
  }, [autoFocus, payload.chat.id])

  // An Escape-dismissed suggestion stays dismissed for this chat view
  // only; switching chats starts fresh.
  useEffect(() => {
    setDismissedSuggestion(null)
  }, [payload.chat.id])

  // Track when the current suggestion arrived so Tab interception can
  // ignore suggestions younger than the grace period (see handleKeyDown).
  useEffect(() => {
    if (suggestedNextStep) suggestionShownAtRef.current = Date.now()
  }, [suggestedNextStep])

  useEffect(() => {
    const textarea = textareaRef.current
    if (!textarea) return

    autosizeChatTextarea(
      textarea,
      ghostSuggestion
        ? {
            acceptControl: ghostSuggestionAcceptRef.current,
            text: ghostSuggestionTextRef.current
          }
        : null
    )
  }, [ghostSuggestion, text])

  useEffect(() => {
    function handleResize() {
      const textarea = textareaRef.current
      if (textarea)
        autosizeChatTextarea(
          textarea,
          ghostSuggestion
            ? {
                acceptControl: ghostSuggestionAcceptRef.current,
                text: ghostSuggestionTextRef.current
              }
            : null
        )
    }

    window.addEventListener("resize", handleResize)
    return () => window.removeEventListener("resize", handleResize)
  }, [ghostSuggestion])

  // The floating composer's rendered height grows with typed lines and
  // attachment/walkthrough rows; report it so ChatColumn can keep the
  // pending-proposal banner, the message stream's bottom padding, and the
  // "new messages" pill from being covered by (or covering) it. Not needed
  // in the non-floating (landing) layout, where the composer is in normal
  // document flow.
  //
  // The banner renders `bottom-full` above the form, absolutely positioned
  // against the wrapper div — CSS absolute positioning means it never
  // enlarges the wrapper's own box, so observing the wrapper (or the form
  // alone) only ever reports the form's height and silently drops the
  // banner's footprint. Instead, measure the union: the form's own height
  // plus however far the banner's top edge sits above the form's top edge
  // (which already bakes in the banner's height and its bottom margin).
  useEffect(() => {
    if (!floating || !onComposerHeightChange) return

    const form = formRef.current
    if (!form || typeof ResizeObserver === "undefined") return

    const measure = () => {
      const formRect = form.getBoundingClientRect()
      const bannerRect = composerBannerStackRef.current?.getBoundingClientRect()
      const height = bannerRect ? Math.max(formRect.height, formRect.bottom - bannerRect.top) : formRect.height
      onComposerHeightChange(height)
    }

    const observer = new ResizeObserver(measure)
    observer.observe(form)
    if (composerBannerStackRef.current) observer.observe(composerBannerStackRef.current)
    return () => {
      observer.disconnect()
      onComposerHeightChange(null)
    }
  }, [floating, onComposerHeightChange, composerBannerStackVisible])

  useEffect(() => {
    if (!attachmentPopoverOpen) return

    function handlePointerDown(event: PointerEvent) {
      const target = event.target as Node | null
      if (!target) return
      if (attachmentPopoverRef.current?.contains(target)) return
      if (addAttachmentButtonRef.current?.contains(target)) return

      setAttachmentPopoverOpen(false)
    }

    document.addEventListener("pointerdown", handlePointerDown)
    return () => document.removeEventListener("pointerdown", handlePointerDown)
  }, [attachmentPopoverOpen])

  useEffect(() => {
    if (!attachmentPopoverOpen) return

    const firstControl =
      attachmentPopoverRef.current?.querySelector<HTMLElement>("[data-autofocus]") ||
      attachmentPopoverRef.current?.querySelector<HTMLElement>("button:not(:disabled), input:not(:disabled), select:not(:disabled)")
    firstControl?.focus()
  }, [attachmentPopoverOpen])

  const preparingMedia =
    pendingMedia > 0 || geminiSheetOpen || nativeScreencastRecording || recorder.state.phase === "starting" || recorder.state.phase === "recording"
  const mediaPendingReason = preparingMedia ? t("actions.mediaPending") : undefined
  const scheduleDisabled = mediaPendingReason || (attachments.length || walkthrough ? t("actions.scheduleTextOnly") : attachmentError || undefined)
  const actions = useComposerActions(payload, queryKey, {
    focus: () => textareaRef.current?.focus(),
    attach: () => fileInputRef.current?.click(),
    dictate: dictation.available
      ? { run: () => void dictation.start(), disabled: ["idle", "error"].includes(dictation.phase) ? undefined : t("actions.busy") }
      : undefined,
    busy:
      send.isPending ||
      systemAction.isPending ||
      systemCommandAction.isPending ||
      runShellCommand.isPending ||
      scheduleMessage.isPending ||
      !!pendingConfirmation,
    files: attachments.map((file) => file.id),
    draft: [text, ...attachments.map((a) => a.name)].join("\n"),
    queue:
      text.trim() || attachments.length
        ? {
            run: () => sendComposerDraft(text, text, true),
            disabled:
              mediaPendingReason ||
              attachmentError ||
              (walkthrough || bangCommandModeActive || findSlashCommand(text, slashCommandContext)
                ? t("actions.plainDraft")
                : attachmentValidationMessage(attachments) || undefined)
          }
        : undefined,
    scheduleDisabled,
    schedule: () => setScheduleModal({ time: "", body: text, fromDraft: true }),
    insert: (quote) => {
      const field = textareaRef.current
      const at = field?.selectionEnd ?? text.length
      const inserted = (at && text[at - 1] !== "\n" ? "\n" : "") + quote
      updateText(text.slice(0, at) + inserted + text.slice(at))
      requestAnimationFrame(() => {
        field?.focus()
        field?.setSelectionRange(at + inserted.length, at + inserted.length)
      })
    },
    shell: shellCommand,
    updateShell: setShellCommand
  })

  return (
    <>
      {actions.form && <ActionForm spec={actions.form} close={actions.close} />}
      {recorder.state.phase === "recording" && nativeRecorderHud && annotationIdleKind === "accessibility" ? (
        // The floating native HUD only fits the terse hint; the actionable
        // System Settings guidance renders here in the page — the ONLY way a
        // desktop user (always on the native HUD) ever sees it.
        <div
          className="rounded border border-amber-200 bg-amber-50 px-3 py-1.5 text-xs text-amber-800 dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-300"
          data-testid="walkthrough-annotate-accessibility-note"
        >
          {t("walkthrough_annotate_accessibility_note")}
        </div>
      ) : null}
      {recorder.state.phase === "recording" && !nativeRecorderHud ? (
        <WalkthroughRecorderHUD
          annotation={
            recorder.annotationAvailable
              ? {
                  // Mode-aware: HOLD reads "Hold ⌃ to draw", TAP reads "⌘⇧A to
                  // draw"; both swap to the drawing variant while the pen is
                  // armed.
                  hint: annotationHintIdle,
                  drawingHint: annotationHintDrawing,
                  drawing: recorder.drawing,
                  surfaceNote: shouldShowAnnotationSurfaceNote(recorder.annotationAvailable, recorder.displaySurface)
                    ? t("walkthrough_annotate_surface_note")
                    : undefined,
                  // In-page guidance for the no-accessibility degrade: name the
                  // System Settings pane that brings hold-to-draw back.
                  accessibilityNote: annotationIdleKind === "accessibility" ? t("walkthrough_annotate_accessibility_note") : undefined
                }
              : undefined
          }
          elapsed={recorder.elapsed}
          labels={{
            recording: t("walkthrough_recording"),
            noMic: t("walkthrough_no_mic"),
            stop: t("walkthrough_stop"),
            discard: t("walkthrough_discard"),
            windowHint: t("walkthrough_window_hint"),
            remaining: (clock) => t("walkthrough_remaining", { clock })
          }}
          micLive={recorder.state.micLive}
          onDiscard={() => recorder.stop({ discard: true })}
          onStop={() => recorder.stop()}
        />
      ) : null}
      {geminiSheetOpen ? (
        <GeminiSetupSheet
          labels={{
            title: t("gemini_setup_title"),
            intro: t("gemini_setup_intro"),
            getKey: t("gemini_setup_get_key"),
            keyPlaceholder: t("gemini_setup_placeholder"),
            validateAndSave: t("gemini_setup_save"),
            validating: t("gemini_setup_validating"),
            stageFormat: t("gemini_stage_format"),
            stageReach: t("gemini_stage_reach"),
            stageVideo: t("gemini_stage_video"),
            saved: t("gemini_setup_saved"),
            keyHelp: t("gemini_setup_key_help")
          }}
          onClose={() => setGeminiSheetOpen(false)}
          onConfigured={() => {
            setGeminiSheetOpen(false)
            void queryClient.invalidateQueries({ queryKey })
            const pending = pendingVideoRef.current
            pendingVideoRef.current = null
            // assumeConfigured: the key was just saved, but this render's
            // payload.gemini_configured is still stale until the refetch
            // lands — without it, intake would re-open the sheet forever.
            if (pending) void intakeWalkthroughVideo(pending.file, { assumeConfigured: true, nativeIntakeId: pending.nativeIntakeId })
          }}
        />
      ) : null}
      {scheduleModal ? (
        <ScheduleMessageModal
          blockedReason={scheduleModal.fromDraft ? scheduleDisabled || (scheduleModal.body !== text ? t("actions.draftChanged") : undefined) : undefined}
          initialBody={scheduleModal.body}
          initialTime={scheduleModal.time}
          submitting={scheduleMessage.isPending}
          onCancel={() => {
            setScheduleModal(null)
            textareaRef.current?.focus()
          }}
          onSchedule={(input) => scheduleMessage.mutate({ ...input, source: scheduleModal.fromDraft ? currentDraft : undefined })}
        />
      ) : null}
      {
        // The pending-proposal banner used to render as a plain in-flow
        // sibling of this form. That worked while the form was in normal
        // flow, but the floating form is `absolute` (its rendered height is
        // content-driven and doesn't push siblings), so the banner ended up
        // painted UNDER the form instead of above it. Wrapping both in one
        // positioned box lets the banner use `bottom-full` to always sit
        // exactly at the form's current top edge, however tall the form
        // grows — no measurement needed for this part.
      }
      <div
        className={
          floating
            ? // Keep the floating composer visually tied to the chat panel edges.
              // The surrounding desktop split now supplies only a narrow resize
              // divider, so the composer should not add the old wide side gutters.
              "absolute left-[max(0.5rem,env(safe-area-inset-left))] right-[max(0.5rem,env(safe-area-inset-right))] bottom-[max(0.5rem,env(safe-area-inset-bottom))] z-10 sm:left-2 sm:right-2 sm:bottom-2"
            : undefined
        }
        data-tour="chat-compose"
      >
        {composerBannerStackVisible ? (
          <div
            className={floating ? "absolute inset-x-0 bottom-full mb-2 flex flex-col gap-2" : "mb-2 flex flex-col gap-2"}
            ref={floating ? composerBannerStackRef : undefined}
          >
            {pendingProposalCount > 0 ? (
              <div className="flex items-center justify-between rounded border border-amber-200 bg-amber-50 px-3 py-1.5 text-xs text-amber-800 shadow-sm dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-300">
                <span>{t("pending_proposal_count", { count: pendingProposalCount })}</span>
                <button
                  className="font-medium underline hover:no-underline"
                  onClick={pendingProposals.length > 0 ? jumpToPending : loadEarlierPendingProposal}
                  type="button"
                >
                  {pendingProposals.length > 0
                    ? pendingProposals.length > 1
                      ? t("jump_pending_proposal", { current: (jumpIndex % pendingProposals.length) + 1, total: pendingProposals.length })
                      : t("jump_up")
                    : canLoadEarlierMessages
                      ? t("load_earlier_messages")
                      : t("scroll_to_top")}
                </button>
              </div>
            ) : null}
            {shellCommand && shellCommandRunning ? (
              <ShellCommandRunningBanner
                chatId={chatId}
                command={shellCommand}
                onError={(error) => onNotice(errorMessage(error, t("command_cancel_error")))}
                onUpdate={setShellCommand}
              />
            ) : null}
            {pendingActionCarouselItems.length > 0 ? (
              <PendingActionCarousel items={pendingActionCarouselItems} queryKey={queryKey} onNotice={onNotice} />
            ) : null}
          </div>
        ) : null}
        <form
          className={`${COMPOSER_SHELL_CLASS} ${isDragOver ? "ring-2 ring-brand" : ""}`}
          onDragEnter={handleDragEnter}
          onDragLeave={handleDragLeave}
          onDragOver={handleDragOver}
          onDrop={handleDrop}
          onSubmit={submit}
          ref={formRef}
        >
          {send.isError ? <div className="mb-2 text-sm text-red-700 dark:text-red-300">{errorMessage(send.error, t("message_failed"))}</div> : null}
          {systemAction.isError ? (
            <div className="mb-2 text-sm text-red-700 dark:text-red-300">{errorMessage(systemAction.error, t("command_failed"))}</div>
          ) : null}
          {attachmentError ? <div className="mb-2 text-sm text-red-700 dark:text-red-300">{attachmentError}</div> : null}
          {annotationError ? (
            <div
              className="mb-2 flex flex-wrap items-center justify-between gap-2 rounded border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-900 dark:border-red-800 dark:bg-red-950 dark:text-red-100"
              role="alert"
            >
              <span>{annotationError.message}</span>
              <span className="flex gap-2">
                <Button onClick={annotationError.retry} variant="secondary">
                  {t("annotation_retry")}
                </Button>
                <Button onClick={() => setAnnotationError(null)} variant="secondary">
                  {t("annotation_dismiss")}
                </Button>
                <Button
                  onClick={() => {
                    setAnnotationError(null)
                    setAnnotatingIndex(null)
                  }}
                  variant="secondary"
                >
                  {t("cancel")}
                </Button>
              </span>
            </div>
          ) : null}
          {dictation.message ? (
            <div className={`mb-2 text-sm ${dictation.messageTone === "error" ? "text-red-700 dark:text-red-300" : "text-gray-600 dark:text-gray-300"}`}>
              {dictation.message}
            </div>
          ) : null}
          {clearConfirmationOpen ? (
            <div className="mb-2 flex flex-wrap items-center justify-between gap-2 rounded border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-100">
              <span>{t("clear_confirm")}</span>
              <span className="flex gap-2">
                <Button disabled={systemAction.isPending} onClick={() => systemAction.mutate({ kind: "clear" })} variant="secondary">
                  {t("clear")}
                </Button>
                <Button disabled={systemAction.isPending} onClick={() => setClearConfirmationOpen(false)} variant="secondary">
                  {t("cancel")}
                </Button>
              </span>
            </div>
          ) : null}
          {queuedMessages.length > 0 ? <QueuedMessages chatId={chatId} messages={queuedMessages} queryKey={queryKey} /> : null}
          <ScratchpadPanel
            agentActive={agentActive}
            chatId={chatId}
            enqueuePath={payload.paths.app_enqueue_message_path}
            items={payload.scratchpad_items || []}
            open={scratchpadOpen || (agentActive && (payload.scratchpad_items || []).length > 0)}
            queryKey={queryKey}
            reorderPath={payload.paths.app_scratchpad_reorder_path}
            text={text}
            attachments={attachments}
            onDismiss={() => setScratchpadOpen(false)}
            onLoadToInput={(draft) => {
              updateText(draft.text)
              setAttachments(composeAttachmentsFromDraft(draft))
              setAttachmentError(null)
            }}
          />
          {pendingConfirmation ? (
            <SlashCommandConfirmation
              commandName={pendingConfirmation.commandName}
              disabled={send.isPending || systemCommandAction.isPending}
              prompt={pendingConfirmation.prompt}
              text={pendingConfirmation.text}
              onCancel={cancelPendingSlashCommand}
              onConfirm={confirmPendingSlashCommand}
            />
          ) : null}
          {commandPaletteOpen ? (
            <SlashCommandPalette
              activeIndex={activeCommandIndex}
              commands={matchingCommands}
              context={{ chat: { pinned: payload.chat.pinned } }}
              query={commandQuery}
              onSelect={(command) => completeSlashCommand(command)}
            />
          ) : null}
          {pickerMode ? (
            <JobEpicPickerPopup
              kind={pickerMode.kind}
              jobState={pickerMode.jobState}
              repositorySlug={payload.chat.repository?.slug ?? null}
              filterByPr={pickerMode.filterByPr}
              onCancel={() => {
                setPickerMode(null)
                textareaRef.current?.focus()
              }}
              onSelect={pickerMode.onSelect}
            />
          ) : null}
          {attachments.length > 0 ? (
            <div className="mb-3 flex flex-wrap gap-2">
              {attachments.map((attachment, index) => (
                <div
                  className="flex max-w-full items-center gap-2 rounded border border-gray-200 bg-gray-50 px-2 py-1 text-sm text-gray-700 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-200"
                  key={`${attachment.name}-${index}`}
                >
                  {isChatRasterImage(attachment.mimeType) ? (
                    <>
                      <button
                        aria-label={t("aria_annotate_attachment", { name: attachment.name })}
                        className="group relative rounded focus:outline-none focus:ring-2 focus:ring-brand"
                        onClick={() => {
                          setAnnotationError(null)
                          setAnnotatingIndex(index)
                        }}
                        type="button"
                      >
                        <img alt="" className="h-8 w-8 rounded object-cover" src={attachment.url} />
                        <span
                          aria-hidden="true"
                          className="absolute inset-0 flex items-center justify-center rounded bg-black/55 text-white opacity-0 transition-opacity group-hover:opacity-100 group-focus-visible:opacity-100"
                        >
                          <PencilIcon className="h-4 w-4" />
                        </span>
                      </button>
                      {annotatingIndex === index ? (
                        <ImageAnnotationModal
                          dataUrl={attachment.url}
                          initialShapes={attachment.shapes}
                          name={attachment.name}
                          originalDataUrl={attachment.url}
                          onClose={() => {
                            setAnnotationError(null)
                            setAnnotatingIndex(null)
                          }}
                          onExportError={(error) => {
                            reportHandledError(error, {
                              surface: "chat_composer",
                              operation: "replace_attachment",
                              stage: "blob_export",
                              recoverability: "retryable",
                              diagnostics: { mime_category: "image" }
                            })
                          }}
                          onDone={(blob, shapes) => replaceAnnotatedAttachment(attachment, blob, shapes)}
                        />
                      ) : null}
                    </>
                  ) : (
                    <span
                      aria-hidden="true"
                      className="flex h-8 w-8 items-center justify-center rounded border border-gray-200 bg-white text-xs font-semibold text-gray-500 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300"
                    >
                      {attachment.mimeType === "application/pdf" ? "PDF" : attachment.mimeType.split("/").at(-1)?.toUpperCase()}
                    </span>
                  )}
                  <span className="max-w-48 truncate" title={attachment.name}>
                    {attachment.name}
                  </span>
                  <button
                    aria-label={t("aria_remove_attachment", { name: attachment.name })}
                    className="rounded p-2 text-gray-500 hover:bg-gray-200 hover:text-gray-700 dark:text-gray-400 dark:hover:bg-gray-700 dark:hover:text-gray-100"
                    onClick={() => removeAttachment(index)}
                    type="button"
                  >
                    <CloseIcon className="h-3.5 w-3.5" />
                  </button>
                </div>
              ))}
            </div>
          ) : null}
          {nativeScreencastRecording ? (
            <div
              className="mb-2 flex items-center gap-2 rounded border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800 dark:border-red-900 dark:bg-red-950 dark:text-red-200"
              role="status"
            >
              <span className="h-2.5 w-2.5 animate-pulse rounded-full bg-red-500" />
              <span className="min-w-0 flex-1">{t("ios_screencast_recording")}</span>
              <button className="font-medium underline" onClick={() => void finishNativeScreencast()} type="button">
                {t("walkthrough_stop")}
              </button>
              <button className="font-medium underline" onClick={() => void finishNativeScreencast(true)} type="button">
                {t("walkthrough_discard")}
              </button>
            </div>
          ) : null}
          {walkthrough ? (
            <div
              className="mb-3 flex w-full items-center gap-3 rounded border border-gray-200 bg-gray-50 px-3 py-2 text-sm dark:border-gray-700 dark:bg-gray-900"
              data-testid="walkthrough-chip"
            >
              <span aria-hidden="true" className="text-base">
                🎬
              </span>
              <span className="min-w-0 flex-1 truncate text-gray-800 dark:text-gray-200">
                {walkthrough.filename}
                {walkthrough.durationSeconds ? <span className="ml-1 text-xs text-gray-500">({formatClock(walkthrough.durationSeconds)})</span> : null}
              </span>
              {walkthrough.status === "ready" ? <span className="text-xs text-gray-500">{t("walkthrough_ready")}</span> : null}
              {walkthrough.status === "uploading" ? (
                <span className="flex items-center gap-2 text-xs text-gray-600 dark:text-gray-300">
                  {t("walkthrough_uploading", { percent: walkthrough.percent })}
                  <span className="h-1.5 w-24 overflow-hidden rounded-full bg-gray-200 dark:bg-gray-700">
                    <span className="block h-full rounded-full bg-brand transition-all" style={{ width: `${walkthrough.percent}%` }} />
                  </span>
                </span>
              ) : null}
              {walkthrough.status === "analyzing" ? (
                <span className="flex items-center gap-1.5 text-xs text-gray-600 dark:text-gray-300">
                  <span className="inline-block h-3 w-3 animate-spin rounded-full border-2 border-brand border-t-transparent" />
                  <AnalyzingHint messages={walkthroughAnalyzingHints} />
                </span>
              ) : null}
              {walkthrough.status === "failed" ? (
                <span className="flex items-center gap-2 text-xs text-red-700 dark:text-red-300">
                  <span className="max-w-64 truncate" title={walkthrough.error}>
                    {walkthrough.error}
                  </span>
                  {walkthrough.id ? (
                    <button className="font-medium underline hover:no-underline" onClick={retryWalkthroughAnalysis} type="button">
                      {t("walkthrough_retry")}
                    </button>
                  ) : null}
                </span>
              ) : null}
              {walkthrough.status === "ready" || walkthrough.status === "failed" ? (
                <button
                  aria-label={t("walkthrough_remove")}
                  className="rounded-full p-2 text-gray-400 hover:bg-gray-200 hover:text-gray-600 dark:hover:bg-gray-700"
                  onClick={() => {
                    if (walkthrough.nativeIntakeId) void acknowledgeNativeIntake(walkthrough.nativeIntakeId)
                    setWalkthrough(null)
                    // Clear any walkthrough-scoped error (e.g. one-at-a-time) so
                    // it can't linger and disable the send button for the next
                    // ordinary message.
                    setAttachmentError(null)
                  }}
                  type="button"
                >
                  <CloseIcon className="h-3.5 w-3.5" />
                </button>
              ) : null}
            </div>
          ) : null}
          {/* `accept` cannot express exact extensionless names such as Dockerfile.
              Leave native filtering off and enforce the shared policy after selection. */}
          <Input
            aria-label={t("chat_attachments")}
            className="hidden"
            disabled={send.isPending || systemAction.isPending}
            multiple
            onChange={(event) => handleAttachmentChange(event.target.files)}
            ref={fileInputRef}
            type="file"
          />
          {payload.chat.conversation_kind === "group" && (payload.chat.participants?.length ?? 0) > 1 ? (
            <p className="mb-1 text-xs text-gray-500 dark:text-gray-400" data-testid="group-mention-hint">
              {t("group_mention_hint")}
            </p>
          ) : null}
          {historyMode ? (
            <div className="mb-1 flex justify-end">
              <span
                className="rounded border border-gray-200 bg-gray-50 px-2 py-0.5 text-xs font-medium text-gray-600 shadow-sm dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300"
                data-testid="chat-history-indicator"
              >
                {t("history_indicator", { index: historyMode.index + 1, total: composerHistory.length })}
              </span>
            </div>
          ) : null}
          {newChatForm ? (
            <div className="mb-2 flex min-w-0 items-center">
              <NewChatRepositorySelector
                currentRepository={payload.chat.repository}
                enabled
                isLoading={newChatRepositories.isLoading}
                isPending={updateRepository.isPending}
                isError={newChatRepositories.isError || updateRepository.isError}
                repositories={newChatRepositories.data?.repositories ?? []}
                selectedRepositoryId={newChatRepositoryId}
                onChange={(nextRepositoryId) => {
                  setNewChatRepositoryId(nextRepositoryId)
                  updateRepository.mutate(nextRepositoryId)
                }}
              />
            </div>
          ) : null}
          <div className="relative">
            <textarea
              aria-controls={mentionPaletteOpen ? "chat-mention-palette" : commandPaletteOpen ? "chat-slash-command-palette" : undefined}
              aria-expanded={mentionPaletteOpen || commandPaletteOpen}
              aria-haspopup="listbox"
              className={`min-h-11 w-full resize-none overflow-y-hidden rounded border py-2.5 pl-3 pr-3 text-base leading-6 focus:ring-brand disabled:bg-gray-50 sm:min-h-9 sm:py-2 sm:text-sm sm:leading-5 dark:placeholder:text-gray-500 dark:disabled:bg-gray-800 ${
                bangCommandModeActive
                  ? "border-red-300 bg-red-50 text-red-700 focus:border-red-400 dark:border-red-800 dark:bg-red-950 dark:text-red-300"
                  : "border-gray-200 bg-white focus:border-brand dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100"
              }`}
              disabled={systemAction.isPending || runShellCommand.isPending}
              onChange={(event) => {
                updateText(event.target.value)
                if (clearConfirmationOpen) setClearConfirmationOpen(false)
              }}
              onKeyDown={handleKeyDown}
              onPaste={handlePaste}
              placeholder={
                ghostSuggestion
                  ? ""
                  : payload.switching_provider
                    ? t("switching_to_provider", { provider: providerLabel(payload.chat.chat_provider ?? "", providerLabels) })
                    : agentActive
                      ? t("queue_followup")
                      : payload.chat.repository
                        ? t("ask_repository")
                        : t("ask_anything")
              }
              onFocus={actions.clearFocus}
              ref={textareaRef}
              required={attachments.length === 0 && walkthrough?.status !== "ready"}
              rows={1}
              value={text}
            />
            {mentionPaletteOpen ? (
              <div
                className="absolute bottom-full z-30 mb-2 max-h-72 w-full overflow-y-auto rounded-xl border border-border bg-surface p-1 shadow-xl"
                id="chat-mention-palette"
                role="listbox"
              >
                {mentionOptions.map((mentionable, index) => (
                  <button
                    aria-selected={index === activeMentionIndex}
                    className={`flex w-full items-center gap-3 rounded-lg px-3 py-2 text-left ${index === activeMentionIndex ? "bg-surface-raised" : "hover:bg-surface-raised"}`}
                    key={`${mentionable.kind}-${mentionable.id}`}
                    onMouseDown={(event) => event.preventDefault()}
                    onClick={() => void selectMention(mentionable)}
                    role="option"
                    type="button"
                  >
                    <Avatar
                      avatarKey={mentionable.avatar_key}
                      avatarUrl={mentionable.avatar_url}
                      accentHex={mentionable.accent_hex}
                      name={mentionable.display_name}
                      size="xs"
                    />
                    <span className="min-w-0 flex-1">
                      <span className="flex items-baseline gap-2">
                        <span className="font-medium text-text-primary">@{mentionable.handle}</span>
                        <span className="truncate text-sm text-text-secondary">{mentionable.display_name}</span>
                      </span>
                      {mentionable.subtitle ? <span className="block truncate text-xs text-text-muted">{mentionable.subtitle}</span> : null}
                    </span>
                    <span className="rounded bg-surface-raised px-1.5 py-0.5 text-[10px] uppercase text-text-muted">
                      {mentionable.add_to_chat ? t("mention_add_to_chat") : t(`mention_kind_${mentionable.kind}`)}
                    </span>
                  </button>
                ))}
              </div>
            ) : null}
            {ghostSuggestion ? (
              <div
                className="pointer-events-none absolute inset-y-0 left-0 right-0 flex items-start gap-2 overflow-hidden py-2.5 pl-3 pr-1.5 text-base leading-6 sm:py-2 sm:text-sm sm:leading-5"
                data-testid="chat-suggestion-ghost"
              >
                <span
                  aria-hidden="true"
                  className="pointer-events-auto max-h-full min-h-0 min-w-0 flex-1 cursor-text overflow-y-auto whitespace-pre-wrap break-words pr-2 text-gray-400 dark:text-gray-500"
                  data-testid="chat-suggestion-ghost-text"
                  ref={ghostSuggestionTextRef}
                  onMouseDown={focusComposerFromGhostSuggestion}
                >
                  {ghostSuggestion}
                </span>
                <button
                  aria-label={t("suggestion_accept_aria", { suggestion: ghostSuggestion })}
                  className="pointer-events-auto grid h-8 w-8 shrink-0 place-items-center rounded text-gray-500 leading-none transition-colors hover:bg-gray-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand focus-visible:ring-offset-2 sm:h-7 sm:w-7 dark:text-gray-300 dark:hover:bg-gray-800 dark:focus-visible:ring-offset-gray-950"
                  data-testid="chat-suggestion-accept-button"
                  onClick={() => acceptGhostSuggestion(ghostSuggestion)}
                  ref={ghostSuggestionAcceptRef}
                  title={t("suggestion_accept")}
                  type="button"
                >
                  <AcceptSuggestionIcon className="h-4 w-4" />
                </button>
              </div>
            ) : null}
            <span aria-live="polite" className="sr-only">
              {ghostSuggestion ? t("suggestion_available", { suggestion: ghostSuggestion }) : ""}
            </span>
            <span aria-live="polite" className="sr-only">
              {historyMode ? t("history_announcement", { index: historyMode.index + 1, total: composerHistory.length }) : ""}
            </span>
          </div>
          <div className="relative mt-1 flex flex-wrap items-center gap-x-1.5 gap-y-1.5 sm:gap-x-2">
            <Button
              aria-controls={attachmentPopoverOpen ? "chat-attachment-popover" : undefined}
              aria-expanded={attachmentPopoverOpen}
              aria-label={t("add_attachment")}
              aria-haspopup="dialog"
              className={`${COMPOSER_ICON_BUTTON_CLASS} ${COMPOSER_BUTTON_HOVER_CLASS} !border-transparent !bg-transparent !text-lg leading-none text-text-primary sm:text-sm`}
              disabled={send.isPending || systemAction.isPending}
              onClick={() => setAttachmentPopoverOpen((open) => !open)}
              ref={addAttachmentButtonRef}
              size="icon"
              variant="secondary"
            >
              +
            </Button>
            {dictation.available ? (
              <DictationButton
                disabled={send.isPending || systemAction.isPending}
                labels={{
                  error: t("dictation_retry"),
                  idle: t("dictation_start"),
                  requesting: t("dictation_requesting"),
                  recording: t("dictation_stop"),
                  transcribing: t("dictation_transcribing"),
                  unavailable: t("dictation_unavailable")
                }}
                phase={dictation.phase}
                onClick={dictation.phase === "recording" ? dictation.stop : dictation.start}
              />
            ) : null}
            <ChatProviderSelector payload={payload} selectedProvider={selectedChatProvider} onChange={setSelectedChatProvider} />
            {payload.chat_capabilities?.mode_selection !== false ? <ChatModeSelector chatId={chatId} payload={payload} queryKey={queryKey} /> : null}
            <ChatModelSelector chatId={chatId} payload={payload} queryKey={queryKey} />
            <ChatEffortSelector chatId={chatId} payload={payload} queryKey={queryKey} onNotice={onNotice} />
            <div className="ml-auto flex items-center gap-1">
              <button
                aria-label={agentActive ? t("enqueue_message") : t("send_message")}
                className={`${COMPOSER_ICON_BUTTON_CLASS} ${COMPOSER_BUTTON_HOVER_CLASS} text-brand`}
                disabled={
                  send.isPending ||
                  systemAction.isPending ||
                  systemCommandAction.isPending ||
                  scheduleMessage.isPending ||
                  runShellCommand.isPending ||
                  (bangCommandModeActive && shellCommandRunning) ||
                  (text.trim().length === 0 && walkthrough?.status !== "ready" && attachments.length === 0) ||
                  pendingConfirmation != null ||
                  attachmentError != null
                }
                type="submit"
              >
                {agentActive ? <EnqueueIcon className="h-5 w-5" /> : <SendIcon className="h-5 w-5" />}
              </button>
              {canStashDraft ? (
                <button
                  aria-label={t("scratchpad_stash")}
                  className={`${COMPOSER_ICON_BUTTON_CLASS} ${COMPOSER_BUTTON_HOVER_CLASS} text-gray-500 disabled:text-gray-300 dark:text-gray-400 dark:disabled:text-gray-600`}
                  disabled={stash.isPending || attachmentError != null}
                  onClick={() => stash.mutate(undefined)}
                  title={agentActive ? t("scratchpad_stash") : t("scratchpad_stash_tab")}
                  type="button"
                >
                  <svg
                    aria-hidden="true"
                    className="h-5 w-5"
                    fill="none"
                    stroke="currentColor"
                    strokeLinecap="round"
                    strokeLinejoin="round"
                    strokeWidth="2"
                    viewBox="0 0 24 24"
                    xmlns="http://www.w3.org/2000/svg"
                  >
                    <path d="M9 5H7a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V7a2 2 0 0 0-2-2h-2" />
                    <rect height="4" rx="1" width="6" x="9" y="3" />
                    <path d="M9 12h6M9 16h4" />
                  </svg>
                </button>
              ) : null}
              {agentActive && !payload.switching_provider ? (
                <StopButton
                  className={`${COMPOSER_ICON_BUTTON_CLASS} text-red-600 hover:bg-red-50 disabled:text-gray-300 dark:text-red-400 dark:hover:bg-red-950 dark:disabled:text-gray-600`}
                  payload={payload}
                  queryKey={queryKey}
                />
              ) : null}
            </div>
            {attachmentPopoverOpen ? (
              <div
                aria-label={t("add_attachment")}
                className="absolute bottom-full left-0 z-20 w-[min(22rem,calc(100%-1.5rem))] overflow-hidden rounded border border-gray-200 bg-white shadow-lg dark:border-gray-700 dark:bg-gray-950"
                id="chat-attachment-popover"
                onKeyDown={handleAttachmentPopoverKeyDown}
                ref={attachmentPopoverRef}
                role="dialog"
              >
                <button
                  className="flex w-full items-center gap-2 px-3 py-2 text-left text-sm text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
                  onClick={openAttachmentFilePicker}
                  type="button"
                >
                  <UploadIcon className="h-4 w-4 shrink-0 text-gray-400" />
                  {t("upload_file")}
                </button>
                {nativeCaptureAvailable() ? (
                  <>
                    {(["camera", "photos", "scan", "files"] as const).map((source) => (
                      <button
                        className="flex w-full items-center gap-2 px-3 py-2 text-left text-sm text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
                        key={source}
                        onClick={() => void openNativeCapture(source)}
                        type="button"
                      >
                        <UploadIcon className="h-4 w-4 shrink-0 text-gray-400" />
                        {t(`native_capture_${source}`)}
                      </button>
                    ))}
                  </>
                ) : null}
                {walkthroughsEnabled ? (
                  <button
                    className="flex w-full items-start gap-2 px-3 py-2 text-left text-sm text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
                    onClick={startWalkthroughRecording}
                    title={t("record_walkthrough_title")}
                    type="button"
                  >
                    <span aria-hidden="true" className="mt-0.5 flex h-4 w-4 shrink-0 items-center justify-center">
                      <span className="h-2.5 w-2.5 rounded-full border-2 border-red-500" />
                    </span>
                    <span className="min-w-0">
                      <span className="block">{t("record_walkthrough")}</span>
                      <span className="mt-0.5 block text-xs text-gray-500 dark:text-gray-400">{t("record_walkthrough_hint")}</span>
                    </span>
                  </button>
                ) : null}
                {walkthroughsEnabled && nativeCaptureAvailable() ? (
                  <button
                    className="flex w-full items-start gap-2 px-3 py-2 text-left text-sm text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
                    onClick={startNativeScreencast}
                    type="button"
                  >
                    <span aria-hidden="true" className="mt-1 h-2.5 w-2.5 shrink-0 rounded-full bg-red-500" />
                    <span>{t("record_ios_screencast")}</span>
                  </button>
                ) : null}
                {!hideScratchpadControls ? (
                  <>
                    <div className="border-t border-gray-100 dark:border-gray-800" />
                    <button
                      className="flex w-full items-center gap-2 px-3 py-2 text-left text-sm text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
                      onClick={() => {
                        setAttachmentPopoverOpen(false)
                        setScratchpadOpen((prev) => !prev)
                      }}
                      type="button"
                    >
                      <svg
                        aria-hidden="true"
                        className="h-4 w-4 shrink-0 text-gray-400"
                        fill="none"
                        stroke="currentColor"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                        strokeWidth="2"
                        viewBox="0 0 24 24"
                        xmlns="http://www.w3.org/2000/svg"
                      >
                        <path d="M9 5H7a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V7a2 2 0 0 0-2-2h-2" />
                        <rect height="4" rx="1" width="6" x="9" y="3" />
                        <path d="M9 12h6M9 16h4" />
                      </svg>
                      {t("scratchpad_title")}
                    </button>
                  </>
                ) : null}
              </div>
            ) : null}
          </div>
        </form>
      </div>
    </>
  )
}

const UNAVAILABLE_SPEECH_TO_TEXT: NonNullable<ChatPayload["speech_to_text"]> = {
  enabled: false,
  modes: {
    backend_streaming: { available: false },
    backend_batch: { available: false },
    browser: { available: false }
  }
}

type DictationPhase = "idle" | "requesting" | "recording" | "transcribing" | "unavailable" | "error"
type DictationMessageTone = "status" | "error"

function useChatDictation({
  capability,
  chatId,
  onTranscript,
  onTranscriptComplete,
  paths
}: {
  capability: NonNullable<ChatPayload["speech_to_text"]>
  chatId: number
  onTranscript: (text: string, final: boolean) => void
  onTranscriptComplete: () => void
  paths: { batch?: string; stream?: string }
}) {
  const { t } = useT("chat")
  const [phase, setPhase] = useState<DictationPhase>(() => (capability.enabled ? "idle" : "unavailable"))
  const [message, setMessage] = useState<string | null>(null)
  const [messageTone, setMessageTone] = useState<DictationMessageTone>("status")
  const recorderRef = useRef<MediaRecorder | null>(null)
  const streamRef = useRef<MediaStream | null>(null)
  const chunksRef = useRef<Blob[]>([])
  const startedAtRef = useRef<number | null>(null)
  const subscriptionRef = useRef<Subscription | null>(null)
  const streamingSequenceRef = useRef(0)
  const streamingUploadRef = useRef<Promise<void>>(Promise.resolve())
  const stoppingRef = useRef(false)
  const fallbackAfterStopRef = useRef(false)
  const discardOnStopRef = useRef(false)
  const browserRecognitionTerminalErrorRef = useRef(false)

  const browserRecognitionAvailable = () => Boolean(speechRecognitionConstructor())
  const available =
    capability.enabled &&
    (capability.modes.backend_streaming.available ||
      capability.modes.backend_batch.available ||
      (capability.modes.browser.available && browserRecognitionAvailable()))

  useEffect(() => {
    if (!capability.enabled) setPhase("unavailable")
  }, [capability.enabled])

  useEffect(() => () => cleanup(), [])

  function cleanup() {
    if (recorderRef.current?.state === "recording") {
      discardOnStopRef.current = true
      recorderRef.current.stop()
    }
    recorderRef.current = null
    browserRecognitionRef.current?.stop()
    browserRecognitionRef.current = null
    streamRef.current?.getTracks().forEach((track) => track.stop())
    streamRef.current = null
    subscriptionRef.current?.unsubscribe()
    subscriptionRef.current = null
    chunksRef.current = []
    startedAtRef.current = null
  }

  async function start() {
    if (!available || phase === "requesting" || phase === "recording" || phase === "transcribing") return
    setMessage(null)
    setMessageTone("status")
    stoppingRef.current = false
    fallbackAfterStopRef.current = false
    browserRecognitionTerminalErrorRef.current = false
    streamingSequenceRef.current = 0
    streamingUploadRef.current = Promise.resolve()

    if (capability.modes.backend_streaming.available && paths.stream) {
      await startBackendStream()
      return
    }

    if (capability.modes.backend_batch.available && paths.batch) {
      await startBackendBatchRecorder()
      return
    }

    await startBrowserRecognition()
  }

  async function startBackendStream() {
    try {
      setPhase("requesting")
      const [mediaStream, streamConfig] = await Promise.all([requestAudioStream(), startChatAudioStream(paths.stream!)])
      startRecorder(mediaStream, {
        mode: "streaming",
        onChunk: (chunk) => sendStreamingChunk(chunk)
      })
      const subscription = getAppConsumer().subscriptions.create(
        { channel: streamConfig.stream.channel, chat_session_id: streamConfig.stream.chat_session_id || chatId },
        {
          connected() {
            subscription.perform("receive", { type: "start", content_type: recorderMimeType() })
          },
          received(data: unknown) {
            handleStreamEvent(data as DictationStreamEvent)
          }
        }
      )
      subscriptionRef.current = subscription
      setPhase("recording")
      setMessage(t("dictation_streaming"))
    } catch (error) {
      cleanup()
      if (capability.modes.backend_batch.available && paths.batch) {
        setMessage(t("dictation_stream_fallback"))
        await startBackendBatchRecorder()
        return
      }
      if (capability.modes.browser.available && browserRecognitionAvailable()) {
        setMessage(t("dictation_browser_fallback"))
        await startBrowserRecognition()
        return
      }
      showError(error, t("dictation_error"))
    }
  }

  async function startBackendBatchRecorder() {
    try {
      setPhase("requesting")
      const mediaStream = await requestAudioStream()
      startRecorder(mediaStream, { mode: "batch" })
      setPhase("recording")
      setMessage(t("dictation_recording_batch"))
    } catch (error) {
      cleanup()
      if (capability.modes.browser.available && browserRecognitionAvailable()) {
        setMessage(t("dictation_browser_fallback"))
        await startBrowserRecognition()
        return
      }
      showError(error, t("dictation_error"))
    }
  }

  async function startBrowserRecognition() {
    const Recognition = speechRecognitionConstructor()
    if (!Recognition) {
      showError(new Error(t("dictation_unavailable")), t("dictation_unavailable"))
      return
    }

    setPhase("recording")
    setMessage(t("dictation_browser_active"))
    const recognition = new Recognition()
    recognition.continuous = true
    recognition.interimResults = true
    recognition.onresult = (event: SpeechRecognitionEventLike) => {
      for (let index = event.resultIndex; index < event.results.length; index += 1) {
        const result = event.results[index]
        onTranscript(result?.[0]?.transcript || "", !!result?.isFinal)
      }
    }
    recognition.onerror = (event: { error?: string }) => {
      if (event.error === "not-allowed") {
        onTranscriptComplete()
        browserRecognitionTerminalErrorRef.current = true
        setPhase("error")
        setMessageTone("error")
        setMessage(t("dictation_permission_denied"))
        return
      }

      if (event.error === "no-speech" || (event.error === "aborted" && stoppingRef.current)) {
        onTranscriptComplete()
        browserRecognitionTerminalErrorRef.current = false
        setPhase("idle")
        setMessageTone("status")
        setMessage(event.error === "no-speech" ? t("dictation_no_speech") : null)
        return
      }

      browserRecognitionTerminalErrorRef.current = true
      onTranscriptComplete()
      setPhase("error")
      setMessageTone("error")
      setMessage(t("dictation_error"))
    }
    recognition.onend = () => {
      onTranscriptComplete()
      setPhase((currentPhase) => {
        if (browserRecognitionTerminalErrorRef.current || currentPhase === "error") return currentPhase
        return "idle"
      })
    }
    recognition.start()
    browserRecognitionRef.current = recognition
  }

  const browserRecognitionRef = useRef<SpeechRecognitionLike | null>(null)

  function stop() {
    stoppingRef.current = true
    browserRecognitionRef.current?.stop()
    browserRecognitionRef.current = null

    if (recorderRef.current?.state === "recording") {
      recorderRef.current.stop()
      return
    }

    subscriptionRef.current?.perform("receive", { type: "stop" })
    cleanup()
    setPhase("idle")
    setMessage(null)
  }

  function startRecorder(mediaStream: MediaStream, options: { mode: "streaming" | "batch"; onChunk?: (chunk: Blob) => void }) {
    streamRef.current = mediaStream
    chunksRef.current = []
    discardOnStopRef.current = false
    startedAtRef.current = Date.now()
    const recorder = new MediaRecorder(mediaStream, { mimeType: recorderMimeType(), audioBitsPerSecond: 32_000 })
    recorderRef.current = recorder
    recorder.ondataavailable = (event: BlobEvent) => {
      if (!event.data || event.data.size === 0) return
      chunksRef.current.push(event.data)
      if (totalBlobBytes(chunksRef.current) > MAX_TRANSCRIPTION_BYTES) {
        showError(new Error(t("dictation_too_large")), t("dictation_too_large"))
        cleanup()
        return
      }
      if (options.onChunk) {
        streamingUploadRef.current = streamingUploadRef.current.then(async () => {
          await options.onChunk?.(event.data)
        })
      }
    }
    recorder.onstop = () => {
      streamRef.current?.getTracks().forEach((track) => track.stop())
      streamRef.current = null
      if (discardOnStopRef.current) {
        chunksRef.current = []
        discardOnStopRef.current = false
        return
      }
      if (options.mode === "streaming" && stoppingRef.current) {
        void streamingUploadRef.current.then(() => subscriptionRef.current?.perform("receive", { type: "stop" }))
        setPhase("transcribing")
        setMessage(t("dictation_transcribing"))
      } else if (options.mode === "streaming" && fallbackAfterStopRef.current) {
        fallbackAfterStopRef.current = false
        void transcribeBufferedAudio()
      } else if (options.mode === "batch") {
        void transcribeBufferedAudio()
      }
    }
    recorder.start(options.mode === "streaming" ? 1000 : undefined)
  }

  async function sendStreamingChunk(chunk: Blob) {
    const audio = await blobToBase64(chunk)
    subscriptionRef.current?.perform("receive", {
      type: "audio_chunk",
      sequence: ++streamingSequenceRef.current,
      audio
    })
  }

  async function transcribeBufferedAudio() {
    if (!paths.batch) return
    const audio = new Blob(chunksRef.current, { type: recorderMimeType() })
    chunksRef.current = []
    if (audio.size < MIN_TRANSCRIPTION_BYTES) {
      onTranscriptComplete()
      cleanup()
      setPhase("idle")
      setMessageTone("error")
      setMessage(t("dictation_no_speech"))
      return
    }
    setPhase("transcribing")
    setMessage(t("dictation_transcribing"))
    try {
      const result = await transcribeChatAudio({
        chatSessionId: chatId,
        file: audio,
        filename: "dictation.webm",
        durationSeconds: durationSeconds(),
        prompt: ""
      })
      onTranscript(result.transcript.text, true)
      setPhase("idle")
      setMessage(null)
      cleanup()
    } catch (error) {
      onTranscriptComplete()
      cleanup()
      if (capability.modes.browser.available && browserRecognitionAvailable()) {
        setMessage(t("dictation_browser_fallback"))
        await startBrowserRecognition()
        return
      }
      showError(error, t("dictation_error"))
    }
  }

  function handleStreamEvent(data: DictationStreamEvent) {
    if (data.type === "transcript_delta") onTranscript(data.text || "", !!data.final)
    if (data.type === "done") {
      onTranscriptComplete()
      cleanup()
      setPhase("idle")
      setMessage(null)
    }
    if (data.type === "error") {
      if (capability.modes.backend_batch.available && paths.batch) {
        setMessage(t("dictation_stream_fallback"))
        if (recorderRef.current?.state === "recording") {
          fallbackAfterStopRef.current = true
          recorderRef.current.stop()
          return
        }
        void transcribeBufferedAudio()
        return
      }
      onTranscriptComplete()
      showError(new Error(data.message || t("dictation_error")), t("dictation_error"))
    }
  }

  function durationSeconds() {
    return startedAtRef.current ? Math.max(1, Math.round((Date.now() - startedAtRef.current) / 1000)) : undefined
  }

  function showError(error: unknown, fallback: string) {
    setPhase("error")
    setMessageTone("error")
    const message = error instanceof DOMException && error.name === "NotAllowedError" ? t("dictation_permission_denied") : errorMessage(error, fallback)
    setMessage(message)
  }

  return { available, message, messageTone, phase, start, stop }
}

function DictationButton({
  disabled,
  labels,
  onClick,
  phase
}: {
  disabled: boolean
  labels: Record<"error" | "idle" | "requesting" | "recording" | "transcribing" | "unavailable", string>
  onClick: () => void
  phase: DictationPhase
}) {
  const active = phase === "error" || phase === "recording" || phase === "requesting" || phase === "transcribing"
  const label =
    phase === "error"
      ? labels.error
      : phase === "requesting"
        ? labels.requesting
        : phase === "recording"
          ? labels.recording
          : phase === "transcribing"
            ? labels.transcribing
            : phase === "unavailable"
              ? labels.unavailable
              : labels.idle

  return (
    <Button
      aria-label={label}
      aria-pressed={phase === "recording"}
      className={`${COMPOSER_ICON_BUTTON_CLASS} ${COMPOSER_BUTTON_HOVER_CLASS} !border-transparent !bg-transparent text-text-primary ${
        active ? "!border-red-300 !bg-red-50 !text-red-700 hover:!bg-red-100 dark:!border-red-800 dark:!bg-red-950 dark:!text-red-300" : ""
      }`}
      disabled={disabled || phase === "requesting" || phase === "transcribing"}
      onClick={onClick}
      size="icon"
      title={label}
      variant="secondary"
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
      >
        <path d="M12 3a3 3 0 0 0-3 3v6a3 3 0 0 0 6 0V6a3 3 0 0 0-3-3Z" />
        <path d="M19 10v2a7 7 0 0 1-14 0v-2" />
        <path d="M12 19v3" />
        <path d="M8 22h8" />
      </svg>
    </Button>
  )
}

type DictationStreamEvent = {
  type?: string
  text?: string
  final?: boolean
  message?: string
}

type SpeechRecognitionEventLike = {
  resultIndex: number
  results: ArrayLike<{ isFinal: boolean; 0?: { transcript: string } }>
}

type SpeechRecognitionLike = {
  continuous: boolean
  interimResults: boolean
  onresult: ((event: SpeechRecognitionEventLike) => void) | null
  onerror: ((event: { error?: string }) => void) | null
  onend: (() => void) | null
  start: () => void
  stop: () => void
}

function speechRecognitionConstructor(): (new () => SpeechRecognitionLike) | null {
  const speechWindow = window as Window & {
    SpeechRecognition?: new () => SpeechRecognitionLike
    webkitSpeechRecognition?: new () => SpeechRecognitionLike
  }
  return speechWindow.SpeechRecognition || speechWindow.webkitSpeechRecognition || null
}

function recorderMimeType() {
  return typeof MediaRecorder !== "undefined" && MediaRecorder.isTypeSupported?.("audio/webm") ? "audio/webm" : "audio/ogg"
}

async function requestAudioStream() {
  await syrusShellBridge()?.dictation?.prewarmMicrophone?.()
  return navigator.mediaDevices.getUserMedia({
    audio: {
      echoCancellation: true,
      noiseSuppression: true,
      autoGainControl: true
    }
  })
}

function totalBlobBytes(chunks: Blob[]) {
  return chunks.reduce((total, chunk) => total + chunk.size, 0)
}

function blobToBase64(blob: Blob) {
  return new Promise<string>((resolve, reject) => {
    const reader = new FileReader()
    reader.onload = () => resolve(String(reader.result || "").split(",", 2)[1] || "")
    reader.onerror = () => reject(reader.error || new Error(i18n.t("chat:audio_read_error")))
    reader.readAsDataURL(blob)
  })
}

// Shared with ChatModeSelector's/ChatModelSelector's identical dropdown shell
// below -- pulled into constants (rather than restated inline a fourth time)
// so this file's design-system class-string ratchet doesn't ratchet up.
const TOOLBAR_DROPDOWN_PANEL_CLASS =
  "absolute bottom-full left-0 z-20 mb-1 min-w-[7rem] overflow-hidden rounded border border-gray-200 bg-white shadow-lg dark:border-gray-700 dark:bg-gray-950"
const TOOLBAR_DROPDOWN_ERROR_CLASS =
  "absolute bottom-full left-0 z-20 mb-1 whitespace-nowrap rounded border border-red-200 bg-white px-2 py-1 text-xs text-red-700 dark:border-red-800 dark:bg-gray-950 dark:text-red-300"

function NewChatRepositorySelector({
  currentRepository,
  enabled,
  isError,
  isLoading,
  isPending,
  repositories,
  selectedRepositoryId,
  onChange
}: {
  currentRepository: ChatRepository | null
  enabled: boolean
  isError: boolean
  isLoading: boolean
  isPending: boolean
  repositories: ChatRepository[]
  selectedRepositoryId: string
  onChange: (repositoryId: string) => void
}) {
  const { t } = useT("chat")
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)
  const repositoryOptions = useMemo(() => {
    const options = [...repositories]
    if (currentRepository && !options.some((repository) => repository.id === currentRepository.id)) options.unshift(currentRepository)
    return options
  }, [currentRepository, repositories])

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

  if (!enabled) return null

  const selectedRepository = repositoryOptions.find((repository) => String(repository.id) === selectedRepositoryId) || null
  const selectedLabel = selectedRepository?.slug ?? t("new_chat_no_repository")
  const disabled = isLoading || isPending

  return (
    <div className="relative flex min-w-0 items-center">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("new_chat_repository_label")}
        className={`${COMPOSER_SELECTOR_TRIGGER_CLASS} max-w-[8.5rem] sm:max-w-[12rem]`}
        data-open={dropdownOpen ? "true" : "false"}
        disabled={disabled}
        onClick={() => setDropdownOpen((open) => !open)}
        ref={buttonRef}
        size="sm"
        title={selectedRepository ? t("new_chat_attached_repository", { repository: selectedRepository.slug }) : t("new_chat_no_repository")}
        variant="secondary"
      >
        <span className="min-w-0 truncate">{selectedLabel}</span>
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
      {selectedRepository ? (
        <button
          aria-label={t("new_chat_remove_repository")}
          className={`${COMPOSER_ICON_BUTTON_CLASS} ${COMPOSER_BUTTON_HOVER_CLASS} -ml-1 text-gray-500 disabled:text-gray-300 dark:text-gray-400 dark:disabled:text-gray-600`}
          disabled={disabled}
          onClick={() => onChange("")}
          title={t("new_chat_remove_repository")}
          type="button"
        >
          <CloseIcon className="h-4 w-4" />
        </button>
      ) : null}
      {dropdownOpen ? (
        <div className={`${TOOLBAR_DROPDOWN_PANEL_CLASS} w-64 max-w-[calc(100vw-2rem)]`} ref={dropdownRef} role="listbox">
          <button
            aria-selected={selectedRepositoryId === ""}
            className={`flex w-full items-center px-3 py-2 text-left text-sm ${
              selectedRepositoryId === "" ? "bg-brand/10 font-medium text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
            }`}
            onClick={() => {
              onChange("")
              setDropdownOpen(false)
            }}
            role="option"
            type="button"
          >
            {t("new_chat_no_repository")}
          </button>
          {repositoryOptions.map((repository) => (
            <button
              aria-selected={String(repository.id) === selectedRepositoryId}
              className={`flex w-full items-center px-3 py-2 text-left text-sm ${
                String(repository.id) === selectedRepositoryId
                  ? "bg-brand/10 font-medium text-brand"
                  : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
              }`}
              key={repository.id}
              onClick={() => {
                onChange(String(repository.id))
                setDropdownOpen(false)
              }}
              role="option"
              type="button"
            >
              <span className="truncate">{repository.slug}</span>
            </button>
          ))}
        </div>
      ) : isError ? (
        <div className={TOOLBAR_DROPDOWN_ERROR_CLASS}>{t("repository_update_error")}</div>
      ) : null}
    </div>
  )
}

// Only offered on an unstarted chat (no messages yet): once the first message
// is sent, the provider is pinned and chat settings display it read-only, so
// this inline control intentionally disappears the moment the landing composer
// stops being a landing composer.
function ChatProviderSelector({
  payload,
  selectedProvider,
  onChange
}: {
  payload: ChatPayload
  selectedProvider: string
  onChange: (provider: string) => void
}) {
  const { t } = useT("chat")
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)

  const configuredOptions = (payload.chat.chat_provider_options || []).filter((option) => option.configured)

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

  if (configuredOptions.length <= 1 || payload.messages.length > 0 || isAgentActive(payload)) return null

  const currentProvider = selectedProvider || payload.chat.chat_provider || payload.chat.effective_chat_provider || ""
  const currentLabel = configuredOptions.find((option) => option.value === currentProvider)?.label ?? currentProvider

  return (
    <div className="relative">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("provider_selector_label")}
        className={`${COMPOSER_SELECTOR_TRIGGER_CLASS} max-w-[6rem] sm:max-w-none`}
        data-open={dropdownOpen ? "true" : "false"}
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
        <div className={TOOLBAR_DROPDOWN_PANEL_CLASS} ref={dropdownRef} role="listbox">
          {configuredOptions.map(({ value, label }) => (
            <button
              aria-selected={currentProvider === value}
              className={`flex w-full items-center px-3 py-2 text-left text-sm ${
                currentProvider === value ? "bg-brand/10 font-medium text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
              }`}
              key={value}
              onClick={() => {
                onChange(value)
                setDropdownOpen(false)
              }}
              role="option"
              type="button"
            >
              {label}
            </button>
          ))}
        </div>
      ) : null}
    </div>
  )
}

function ChatModeSelector({ chatId, payload, queryKey }: { chatId: string; payload: ChatPayload; queryKey: ChatQueryKey }) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)

  const modeOptions: Array<{ value: ChatMode; label: string }> = [
    { value: "planning", label: t("mode_planning") },
    ...(payload.coding_mode_enabled ? [{ value: "coding" as ChatMode, label: t("mode_coding") }] : []),
    ...(payload.local_mode_enabled ? [{ value: "local" as ChatMode, label: t("mode_local") }] : [])
  ]

  const mode = useMutation({
    mutationFn: (value: ChatMode) => updateChatMode(chatId, value),
    onSuccess: (updated) => {
      const chatPayload = mergeChatPayloadUpdate(queryClient, queryKey, updated)
      updateRecentChatCache(queryClient, chatPayload.chat)
    }
  })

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

  if (modeOptions.length <= 1 || isAgentActive(payload)) return null

  const currentMode = payload.chat.mode || "planning"
  const currentLabel = modeOptions.find((opt) => opt.value === currentMode)?.label ?? t("mode_planning")

  return (
    <div className="relative">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("mode_selector_label")}
        className={`${COMPOSER_SELECTOR_TRIGGER_CLASS} max-w-[4.5rem] sm:max-w-none`}
        data-open={dropdownOpen ? "true" : "false"}
        disabled={mode.isPending}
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
        <div className={TOOLBAR_DROPDOWN_PANEL_CLASS} ref={dropdownRef} role="listbox">
          {modeOptions.map(({ value, label }) => (
            <button
              aria-selected={currentMode === value}
              className={`flex w-full items-center px-3 py-2 text-left text-sm ${
                currentMode === value ? "bg-brand/10 font-medium text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
              }`}
              key={value}
              onClick={() => {
                mode.mutate(value)
                setDropdownOpen(false)
              }}
              role="option"
              type="button"
            >
              {label}
            </button>
          ))}
        </div>
      ) : mode.isError ? (
        <div className={TOOLBAR_DROPDOWN_ERROR_CLASS}>{t("mode_update_error")}</div>
      ) : null}
    </div>
  )
}

function ChatModelSelector({ chatId, payload, queryKey }: { chatId: string; payload: ChatPayload; queryKey: ChatQueryKey }) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)
  const agentActive = isAgentActive(payload)

  const updateModel = useMutation({
    mutationFn: (model: string | null) => updateChatModel(chatId, model),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
    }
  })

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

  const models = payload.chat.available_chat_models
  if (!models || models.length === 0 || agentActive) return null

  const currentModel = payload.chat.chat_model ?? null
  const currentLabel = models.find((m) => m.value === currentModel)?.label ?? t("chat_model_default")

  return (
    <div className="relative">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("aria_chat_model")}
        className={`${COMPOSER_SELECTOR_TRIGGER_CLASS} max-w-[4.5rem] sm:max-w-none`}
        data-open={dropdownOpen ? "true" : "false"}
        disabled={updateModel.isPending}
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
        <div className={TOOLBAR_DROPDOWN_PANEL_CLASS} ref={dropdownRef} role="listbox">
          <button
            aria-selected={currentModel === null}
            className={`flex w-full items-center px-3 py-2 text-left text-sm ${currentModel === null ? "bg-brand/10 font-medium text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"}`}
            onClick={() => {
              updateModel.mutate(null)
              setDropdownOpen(false)
            }}
            role="option"
            type="button"
          >
            {t("chat_model_default")}
          </button>
          {models.map((model) => (
            <button
              aria-selected={currentModel === model.value}
              className={`flex w-full items-center px-3 py-2 text-left text-sm ${currentModel === model.value ? "bg-brand/10 font-medium text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"}`}
              key={model.value}
              onClick={() => {
                updateModel.mutate(model.value)
                setDropdownOpen(false)
              }}
              role="option"
              type="button"
            >
              {model.label}
            </button>
          ))}
        </div>
      ) : null}
    </div>
  )
}

function ChatEffortSelector({
  chatId,
  payload,
  queryKey,
  onNotice
}: {
  chatId: string
  payload: ChatPayload
  queryKey: ChatQueryKey
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const [dropdownOpen, setDropdownOpen] = useState(false)
  const buttonRef = useRef<HTMLButtonElement | null>(null)
  const dropdownRef = useRef<HTMLDivElement | null>(null)

  const effortOptions: Array<{ value: string | null; label: string }> = [
    { value: null, label: t("effort_none") },
    { value: "medium", label: t("effort_medium") },
    { value: "high", label: t("effort_high") }
  ]

  const updateEffort = useMutation({
    mutationFn: (effort: string | null) => updateChatEffort(chatId, effort),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
    },
    onError: () => {
      onNotice(t("effort_update_error"))
    }
  })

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

  if (payload.chat.effective_chat_provider !== "claude" || isAgentActive(payload)) return null

  const currentEffort = payload.chat.chat_effort ?? null
  const currentLabel = effortOptions.find((opt) => opt.value === currentEffort)?.label ?? t("effort_none")

  return (
    <div className="relative hidden sm:block">
      <Button
        aria-expanded={dropdownOpen}
        aria-haspopup="listbox"
        aria-label={t("effort_label")}
        className={`${COMPOSER_SELECTOR_TRIGGER_CLASS} max-w-[5.5rem] sm:max-w-none`}
        data-open={dropdownOpen ? "true" : "false"}
        disabled={updateEffort.isPending}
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
          className="absolute bottom-full right-0 z-20 mb-1 min-w-[7rem] overflow-hidden rounded border border-gray-200 bg-white shadow-lg dark:border-gray-700 dark:bg-gray-950"
          ref={dropdownRef}
          role="listbox"
        >
          {effortOptions.map(({ value, label }) => (
            <button
              aria-selected={currentEffort === value}
              className={`flex w-full items-center px-3 py-2 text-left text-sm ${currentEffort === value ? "bg-brand/10 font-medium text-brand" : "text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"}`}
              key={value ?? "none"}
              onClick={() => {
                updateEffort.mutate(value)
                setDropdownOpen(false)
              }}
              role="option"
              type="button"
            >
              {label}
            </button>
          ))}
        </div>
      ) : null}
    </div>
  )
}

function prefillScheduleModal(argsText: string) {
  const trimmed = argsText.trim()
  if (!trimmed) return { time: "", body: "" }

  const firstSpace = trimmed.search(/\s/)
  if (firstSpace === -1) return { time: trimmed, body: "" }

  return {
    time: trimmed.slice(0, firstSpace),
    body: trimmed.slice(firstSpace + 1).trim()
  }
}

function confirmationForSlashCommand(commandName: SlashCommand["name"], text: string): PendingSlashCommandConfirmation {
  if (commandName === "/approve") {
    const match = findSlashCommand(text)
    const id = match ? numericArg(match.argsText) : null
    if (id) return { commandName, text: `/approve ${id}`, prompt: `Approve JOB-${id} for landing?` }
  }

  return { commandName, text }
}

function SlashCommandConfirmation({
  commandName,
  disabled,
  prompt,
  text,
  onCancel,
  onConfirm
}: {
  commandName: SlashCommand["name"]
  disabled: boolean
  prompt?: string
  text: string
  onCancel: () => void
  onConfirm: () => void
}) {
  const { t } = useT("chat")
  return (
    <div className="mb-3 rounded border border-amber-200 bg-amber-50 p-3 dark:border-amber-900 dark:bg-amber-950/40">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="min-w-0">
          <div className="text-xs font-semibold uppercase tracking-wide text-amber-700 dark:text-amber-300">
            {t("confirm_command", { command: commandName })}
          </div>
          {prompt ? (
            <div className="mt-1 break-words text-sm text-gray-900 dark:text-gray-100">{prompt}</div>
          ) : (
            <div className="mt-1 break-words font-mono text-sm text-gray-900 dark:text-gray-100">{text}</div>
          )}
        </div>
        <div className="flex shrink-0 gap-2">
          <Button disabled={disabled} onClick={onCancel} variant="secondary">
            {t("cancel")}
          </Button>
          <Button disabled={disabled} onClick={onConfirm} variant="primary">
            {t("confirm")}
          </Button>
        </div>
      </div>
    </div>
  )
}

function SlashCommandPalette({
  activeIndex,
  commands,
  context,
  query,
  onSelect
}: {
  activeIndex: number
  commands: SlashCommand[]
  context: { chat: { pinned?: boolean } }
  query: string
  onSelect: (command: SlashCommand) => void
}) {
  const { t } = useT("chat")
  const activeRef = useCallback((el: HTMLButtonElement | null) => {
    el?.scrollIntoView({ block: "nearest" })
  }, [])
  return (
    <div
      aria-label={t("aria_slash_commands")}
      className="absolute bottom-full left-3 right-3 z-10 mb-2 max-h-[calc(var(--chat-visual-viewport-height,100dvh)-9rem)] overflow-y-auto rounded border border-gray-200 bg-white shadow-lg overscroll-contain dark:border-gray-700 dark:bg-gray-950"
      id="chat-slash-command-palette"
      role="listbox"
    >
      {commands.map((command, index) => {
        const signature = slashCommandSignature(command)
        const active = index === activeIndex

        return (
          <button
            aria-selected={active}
            className={`flex w-full items-start gap-3 px-3 py-2 text-left text-sm ${active ? "bg-brand/10" : "hover:bg-gray-50 dark:hover:bg-gray-900"}`}
            key={command.name}
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => onSelect(command)}
            ref={active ? activeRef : undefined}
            role="option"
            type="button"
          >
            <span className="min-w-0 flex-1">
              <span className="flex flex-wrap items-baseline gap-x-2">
                <span className="font-mono font-semibold text-gray-900 dark:text-gray-100">{highlightSlashCommand(command.name, query)}</span>
                {signature.length > 0 ? <span className="font-mono text-xs text-gray-500 dark:text-gray-400">{signature}</span> : null}
              </span>
              <span className="mt-0.5 block text-xs text-gray-500 dark:text-gray-400">{slashCommandDescription(command, context, t)}</span>
            </span>
            <span
              className={`shrink-0 rounded px-1.5 py-0.5 text-2xs font-semibold uppercase ${command.kind === "system" ? "bg-cyan-50 text-cyan-700 dark:bg-cyan-950 dark:text-cyan-200" : "bg-amber-50 text-amber-700 dark:bg-amber-950 dark:text-amber-200"}`}
            >
              {command.kind}
            </span>
          </button>
        )
      })}
    </div>
  )
}

function highlightSlashCommand(name: string, query: string) {
  if (query.length === 0) return name

  const start = name.slice(1).toLowerCase().indexOf(query)
  if (start < 0) return name

  const from = start + 1
  const to = from + query.length
  return (
    <>
      {name.slice(0, from)}
      <mark className="bg-yellow-200 px-0 dark:bg-yellow-700 dark:text-gray-950">{name.slice(from, to)}</mark>
      {name.slice(to)}
    </>
  )
}

function QueuedMessages({ chatId, messages, queryKey }: { chatId: string; messages: ChatQueuedMessage[]; queryKey: ChatQueryKey }) {
  const { t } = useT("chat")
  return (
    <div className="mb-3 space-y-2 border-b border-gray-100 pb-3 dark:border-gray-800">
      <div className="text-xs font-semibold uppercase tracking-wide text-gray-500 dark:text-gray-400">{t("queued_messages")}</div>
      {messages.map((message, index) => (
        <QueuedMessageRow chatId={chatId} key={message.id} message={message} position={index + 1} queryKey={queryKey} />
      ))}
    </div>
  )
}

function QueuedMessageRow({ chatId, message, position, queryKey }: { chatId: string; message: ChatQueuedMessage; position: number; queryKey: ChatQueryKey }) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const search = queryKey[2]
  const [editing, setEditing] = useState(false)
  const [draft, setDraft] = useState(message.text)
  const messageDraft: ChatDraftMessage = { text: message.text, attachments: message.attachments || [] }
  const update = useMutation({
    mutationFn: () => updateQueuedChatMessage(appendSearch(message.app_update_path, search), draft),
    onSuccess: (updated) => {
      mergeChatPayloadUpdate(queryClient, queryKey, updated)
      setEditing(false)
    }
  })
  const remove = useMutation({
    mutationFn: () => deleteQueuedChatMessage(appendSearch(message.app_delete_path, search)),
    onSuccess: (updated) => mergeChatPayloadUpdate(queryClient, queryKey, updated)
  })
  const stash = useMutation({
    mutationFn: async () => {
      const afterCreate = await createScratchpadItem(chatId, messageDraft)
      mergeChatPayloadUpdate(queryClient, queryKey, afterCreate)
      return deleteQueuedChatMessage(appendSearch(message.app_delete_path, search))
    },
    onSuccess: (updated) => mergeChatPayloadUpdate(queryClient, queryKey, updated)
  })

  useEffect(() => {
    if (!editing) setDraft(message.text)
  }, [editing, message.text])

  if (editing) {
    return (
      <div className="rounded border border-brand/30 bg-brand/10 p-2">
        {update.isError ? (
          <div className="mb-2 text-xs text-red-700 dark:text-red-300">{errorMessage(update.error, t("queued_message_update_error"))}</div>
        ) : null}
        <textarea
          aria-label={t("aria_edit_queued_message", { position })}
          className="min-h-16 w-full resize-y rounded border border-brand/30 bg-white px-2 py-1.5 text-sm focus:border-brand focus:ring-brand dark:bg-gray-950 dark:text-gray-100"
          onChange={(event) => setDraft(event.target.value)}
          value={draft}
        />
        <div className="mt-2 flex justify-end gap-2">
          <Button disabled={update.isPending} onClick={() => setEditing(false)} size="sm" variant="secondary">
            {t("cancel")}
          </Button>
          <Button
            disabled={update.isPending || (draft.trim().length === 0 && (message.attachments || []).length === 0)}
            onClick={() => update.mutate()}
            size="sm"
            variant="primary"
          >
            {t("save")}
          </Button>
        </div>
      </div>
    )
  }

  return (
    <div>
      <div className="flex items-start gap-2 rounded border border-gray-200 bg-gray-50 px-2 py-1.5 dark:border-gray-700 dark:bg-gray-800">
        <span className="mt-0.5 shrink-0 text-xs font-medium text-gray-500 dark:text-gray-400">{position}</span>
        <button className="min-w-0 flex-1 text-left text-sm text-gray-700 hover:text-brand dark:text-gray-200" onClick={() => setEditing(true)} type="button">
          <span className="line-clamp-2 whitespace-pre-wrap break-words">{message.text || t("attachment_only_draft")}</span>
          <DraftAttachmentIndicator attachments={message.attachments || []} />
        </button>
        <button
          aria-label={t("scratchpad_stash")}
          className="rounded p-2 text-gray-400 hover:bg-white hover:text-brand disabled:text-gray-300 dark:text-gray-500 dark:hover:bg-gray-700 dark:disabled:text-gray-700"
          disabled={stash.isPending || remove.isPending}
          onClick={() => stash.mutate()}
          title={t("scratchpad_stash")}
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
            <path d="M9 5H7a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V7a2 2 0 0 0-2-2h-2" />
            <rect height="4" rx="1" width="6" x="9" y="3" />
            <path d="M9 12h6M9 16h4" />
          </svg>
        </button>
        <button
          aria-label={t("aria_delete_queued_message", { position })}
          className="rounded p-2 text-gray-400 hover:bg-white hover:text-red-600 disabled:text-gray-300 dark:text-gray-500 dark:hover:bg-gray-700 dark:hover:text-red-300 dark:disabled:text-gray-700"
          disabled={remove.isPending || stash.isPending}
          onClick={() => remove.mutate()}
          type="button"
        >
          <CloseIcon className="h-4 w-4" />
        </button>
      </div>
      {stash.isError ? <div className="mt-0.5 text-xs text-red-700 dark:text-red-300">{errorMessage(stash.error, t("scratchpad_move_error"))}</div> : null}
    </div>
  )
}

function DraftAttachmentIndicator({ attachments }: { attachments: ChatDraftMessage["attachments"] }) {
  const { t } = useT("chat")
  if (!attachments || attachments.length === 0) return null

  const imageCount = attachments.filter((attachment) => isChatRasterImage(attachment.mime_type)).length
  const label = imageCount === attachments.length ? t("image_count", { count: attachments.length }) : t("attachment_count", { count: attachments.length })

  return (
    <span className="mt-1 inline-flex max-w-full items-center gap-1 rounded border border-gray-200 bg-white px-1.5 py-0.5 text-[11px] text-gray-500 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-300">
      <span aria-hidden="true">+</span>
      <span className="truncate">{label}</span>
    </span>
  )
}

function composeAttachmentsFromDraft(draft: ChatDraftMessage): ChatComposeAttachment[] {
  return (draft.attachments || []).map((attachment) => ({
    id: attachment.id,
    name: attachment.name,
    mimeType: attachment.mime_type,
    url: attachment.url,
    size: attachment.size
  }))
}

function approximateBase64Bytes(data: string) {
  const base64 = data.replace(/^data:[^;]+;base64,/, "")
  const padding = base64.endsWith("==") ? 2 : base64.endsWith("=") ? 1 : 0
  return Math.max(0, Math.ceil((base64.length * 3) / 4) - padding)
}

function autosizeChatTextarea(textarea: HTMLTextAreaElement, ghostSuggestion: { acceptControl: HTMLElement | null; text: HTMLElement | null } | null = null) {
  textarea.style.height = "auto"

  const style = window.getComputedStyle(textarea)
  const lineHeight = parsePixelValue(style.lineHeight) || 20
  const verticalPadding = parsePixelValue(style.paddingTop) + parsePixelValue(style.paddingBottom)
  const verticalBorder = parsePixelValue(style.borderTopWidth) + parsePixelValue(style.borderBottomWidth)
  const minHeight = lineHeight + verticalPadding + verticalBorder
  const maxHeight = lineHeight * CHAT_COMPOSE_MAX_ROWS + verticalPadding + verticalBorder
  const ghostSuggestionControlHeight = ghostSuggestion?.acceptControl
    ? ghostSuggestion.acceptControl.getBoundingClientRect().height || ghostSuggestion.acceptControl.offsetHeight
    : 0
  const measuredHeight = ghostSuggestion?.text
    ? Math.max(ghostSuggestion.text.scrollHeight, ghostSuggestionControlHeight) + verticalPadding + verticalBorder
    : textarea.scrollHeight
  const nextHeight = Math.min(Math.max(measuredHeight, minHeight), maxHeight)

  textarea.style.height = `${nextHeight}px`
  textarea.style.overflowY = measuredHeight > maxHeight ? "auto" : "hidden"
}

function useSubmitChatWithEnter() {
  const [enabled, setEnabled] = useState(isDesktopChatViewport)

  useEffect(() => {
    const update = () => setEnabled(isDesktopChatViewport())
    update()
    window.addEventListener("resize", update)
    return () => window.removeEventListener("resize", update)
  }, [])

  return enabled
}

function StopButton({ className, payload, queryKey }: { className?: string; payload: ChatPayload; queryKey: ChatQueryKey }) {
  const { t } = useT("chat")
  const queryClient = useQueryClient()
  const search = queryKey[2]
  const stopRequestedAt = payload.chat?.stop_requested_at
  const stop = useMutation({
    mutationFn: () => stopChat(appendSearch(payload.paths.app_stop_path, search)),
    onSuccess: (updated) => mergeChatPayloadUpdate(queryClient, queryKey, updated)
  })
  return (
    <button
      aria-label={t("aria_stop_agent")}
      className={className ?? STOP_BUTTON_CLASS}
      disabled={Boolean(stopRequestedAt) || stop.isPending}
      onClick={() => stop.mutate()}
      type="button"
    >
      <StopIcon className={`h-5 w-5 ${stopRequestedAt || stop.isPending ? "opacity-50" : ""}`} />
    </button>
  )
}

function ShellCommandRunningBanner({
  chatId,
  command,
  onError,
  onUpdate
}: {
  chatId: string
  command: ChatShellCommandRecord
  onError: (error: unknown) => void
  onUpdate: (record: ChatShellCommandRecord) => void
}) {
  const { t } = useT("chat")
  return (
    <div className={SHELL_COMMAND_RUNNING_BANNER_CLASSNAME} data-testid="shell-command-running-banner">
      <div className="min-w-0 flex-1">
        <div className="font-medium">{t("shell_command_running")}</div>
        <div className="truncate font-mono text-text-primary" title={command.command}>
          {command.command}
        </div>
      </div>
      <ShellCommandStopButton
        chatId={chatId}
        className="inline-flex shrink-0 items-center gap-1 rounded px-2 py-1 font-medium text-danger-text hover:bg-danger-surface disabled:text-warning-text disabled:opacity-60"
        command={command}
        label={t("shell_command_stop")}
        onError={onError}
        onUpdate={onUpdate}
      />
    </div>
  )
}

// the chat shell-command cancellation feature `!` command mode: cancels the in-flight ChatShellCommand, reusing
// StopButton's icon so stop controls read as one family.
// `onUpdate` hands the (still `running: true` — the kill is only requested
// here, not yet applied) response record back to the composer; the effect
// that watches payload.messages is what actually clears it once
// ChatShellCommandJob finalizes and posts the completion message.
function ShellCommandStopButton({
  chatId,
  className,
  command,
  label,
  onError,
  onUpdate
}: {
  chatId: string
  className?: string
  command: ChatShellCommandRecord
  label?: string
  onError: (error: unknown) => void
  onUpdate: (record: ChatShellCommandRecord) => void
}) {
  const { t } = useT("chat")
  const cancel = useMutation({
    mutationFn: () => cancelChatShellCommand(chatId, command.id),
    onSuccess: onUpdate,
    onError
  })
  return (
    <button aria-label={t("aria_stop_shell_command")} className={className} disabled={cancel.isPending} onClick={() => cancel.mutate()} type="button">
      <StopIcon className={`h-5 w-5 ${cancel.isPending ? "opacity-50" : ""}`} />
      {label ? <span>{label}</span> : null}
    </button>
  )
}

function composerHistoryKey(chatId: string) {
  return CHAT_HISTORY_KEY_PREFIX + chatId
}

function readComposerHistory(chatId: string) {
  try {
    const parsed = JSON.parse(window.localStorage.getItem(composerHistoryKey(chatId)) || "[]")
    return Array.isArray(parsed) ? parsed.filter((item): item is string => typeof item === "string") : []
  } catch (_error) {
    // handled-error-expected: local storage can be unavailable in hardened browser modes.
    return []
  }
}

function writeComposerHistory(chatId: string, prompt: string | undefined | null) {
  const trimmed = prompt?.trim()
  const current = readComposerHistory(chatId)
  if (!trimmed) return current

  const next = [...current.filter((entry) => entry !== trimmed), trimmed].slice(-CHAT_HISTORY_LIMIT)
  try {
    window.localStorage.setItem(composerHistoryKey(chatId), JSON.stringify(next))
  } catch (_error) {
    // handled-error-expected: local storage can be unavailable in hardened browser modes.
  }
  return next
}

function caretIsOnFirstLine(textarea: HTMLTextAreaElement) {
  if (textarea.selectionStart !== textarea.selectionEnd) return false
  return !textarea.value.slice(0, textarea.selectionStart).includes("\n")
}

function caretIsOnLastLine(textarea: HTMLTextAreaElement) {
  if (textarea.selectionStart !== textarea.selectionEnd) return false
  return !textarea.value.slice(textarea.selectionEnd).includes("\n")
}

function findProposalBySlug(payload: ChatPayload, slug: string): { app_reject_path: string } | null {
  const normalized = slug.trim().toLowerCase()
  if (!normalized) return null

  for (const message of payload.messages) {
    const proposal = message.proposal
    if (!proposal) continue
    if (proposal.slug.toLowerCase() === normalized) return proposal

    const child = proposal.children?.find((item) => item.slug.toLowerCase() === normalized)
    if (child) return child
  }

  return null
}

function scrollToLastProposalCard() {
  const messages = Array.from(document.querySelectorAll<HTMLElement>('[id^="chat_message_"]'))
  const target = messages.filter((message) => message.querySelector("[data-proposal-card]")).at(-1)
  if (!target) return false

  target.scrollIntoView({ behavior: "smooth", block: "start" })
  return true
}
