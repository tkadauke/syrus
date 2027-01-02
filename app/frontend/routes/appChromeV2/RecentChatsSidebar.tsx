import { ChevronDownIcon, HideIcon, PlusIcon, TargetIcon, TeamIcon } from "./icons"
import { type ChatSection, activeChatIdFromPath, chatSectionsFromPayload, recentChatLinkClass, sidebarChatTitle, withRoutePrefix } from "./helpers"
import { FloatingPortal, autoUpdate, flip, offset, shift, useFloating, useMergeRefs } from "@floating-ui/react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Fragment, type FormEvent, type ReactNode, useCallback, useEffect, useMemo, useRef, useState } from "react"
import type { TFunction } from "i18next"
import { createPortal } from "react-dom"
import { useTranslation } from "react-i18next"
import { Link, useLocation, useNavigate } from "react-router-dom"
import {
  DEFAULT_CHAT_SIDEBAR_SETTINGS,
  cancelCodingCheckout,
  createChatFromAction,
  deleteChat,
  fetchCoworkerChatsFromAction,
  fetchChatGroupsPage,
  fetchChats,
  fetchMoreChatsForGroup,
  markChatRead,
  markChatUnread,
  renameChat,
  unarchiveChat,
  updateChatPinned,
  type ChatGroupRecord,
  type ChatJobSummary,
  type ChatMode,
  type ChatNavRecord,
  type ChatSidebarAgentOption,
  type ChatSidebarGroupBy,
  type ChatSidebarPerGroup,
  type ChatSidebarSettings,
  type ChatSidebarSortBy,
  type ChatType,
  type ChatsIndexPayload
} from "../../api/chats"
import { ApiError } from "../../api/client"
import { Button } from "../../components/Button"
import { CloseIcon } from "../../components/CloseIcon"
import { CopyableSlug } from "../../components/CopyableSlug"
import { Input } from "../../components/Input"
import { Avatar } from "../../components/Avatar"
import { PinIcon } from "../../components/PinIcon"
import { ProviderAvailabilityWarning } from "../../components/ProviderAvailabilityWarning"
import type { ProviderAvailability } from "../../api/providerAvailability"
import { SlugHoverCard } from "../../components/SlugHoverCard"
import { Surface, surfaceClasses } from "../../components/ui"
import { useDismissiblePopup } from "../../lib/useDismissiblePopup"
import {
  recentChatsQueryKey,
  refreshRecentChats,
  removeRecentChatFromCache,
  setOpenRecentChatId,
  updateChatUnread,
  updateRecentChatCache
} from "../../lib/chatCache"
import { useChatBookmarks } from "../chat/bookmarks"
import { WorkStatusIcon, WorkStatusProgress } from "../../components/WorkStatus"
import { resolveJobStatus } from "../../lib/workStatus"

const SIDEBAR_SETTINGS_KEY = "syrus.recent_chats_sidebar.settings"
const EXPANDED_COWORKER_THREADS_KEY = "syrus.recent_chats_sidebar.expanded_coworker_threads"
const DEFAULT_SIDEBAR_SETTINGS = DEFAULT_CHAT_SIDEBAR_SETTINGS
const GROUP_BY_OPTIONS: Array<{ value: ChatSidebarGroupBy; label: string }> = [
  { value: "date", label: "recent_chats_options.group_by.date" },
  { value: "repository", label: "recent_chats_options.group_by.repository" },
  { value: "status", label: "recent_chats_options.group_by.status" },
  { value: "mode", label: "recent_chats_options.group_by.mode" },
  { value: "chat_type", label: "recent_chats_options.group_by.chat_type" },
  { value: "agent", label: "recent_chats_options.group_by.agent" }
]
const CHAT_TYPE_OPTIONS: Array<{ value: ChatType; label: string }> = [
  { value: "agent", label: "recent_chats_options.chat_type.agent" },
  { value: "group", label: "recent_chats_options.chat_type.group" },
  { value: "external", label: "recent_chats_options.chat_type.external" }
]
const SORT_BY_OPTIONS: Array<{ value: ChatSidebarSortBy; label: string }> = [
  { value: "name", label: "recent_chats_options.sort_by.name" },
  { value: "date_created", label: "recent_chats_options.sort_by.date_created" },
  { value: "last_activity", label: "recent_chats_options.sort_by.last_activity" }
]
const PER_GROUP_OPTIONS: ChatSidebarPerGroup[] = [5, 10, 15, 20]
const SIDEBAR_MENU_ROW_CLASS = "flex w-full items-center gap-3 px-3 py-2 text-left text-text-primary hover:bg-surface-subtle"
const SIDEBAR_ACTION_BUTTON_CLASS = "flex w-full items-center gap-2 px-3 py-1.5 text-left text-sm text-text-primary hover:bg-surface-subtle"
const SIDEBAR_DANGER_BUTTON_CLASS =
  "flex w-full items-center gap-2 px-3 py-2 text-left text-danger-text hover:bg-danger-surface disabled:cursor-not-allowed disabled:opacity-60"
const SIDEBAR_DIVIDER_CLASS = "my-1 border-t border-border"
const SIDEBAR_DIALOG_CLOSE_CLASS = "rounded p-1 text-text-secondary hover:bg-surface-subtle hover:text-text-primary"
const RECENT_CHATS_ICON_BUTTON_CLASS =
  "inline-flex h-6 w-6 shrink-0 items-center justify-center rounded p-0 text-gray-500 hover:bg-gray-100 hover:text-brand focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:text-gray-400 dark:hover:bg-gray-800"
const RECENT_CHAT_ACTION_SLOT_CLASS = "relative flex h-6 w-6 shrink-0 items-center justify-center"
const RECENT_CHAT_MARKER_SLOT_CLASS = "relative flex shrink-0 items-center"
const RECENT_CHAT_MARKER_CELL_CLASS = "inline-flex h-3.5 w-3.5 shrink-0 items-center justify-center"

// Recent-chats sidebar extracted from AppChromeV2.tsx: the recent-chats list
// (RecentChatsSidebar) with its activity marker and per-chat actions menu.
// Entry point rendered by the sidebar. Depends only on leaf modules.

function findScrollParent(el: HTMLElement): HTMLElement | null {
  let parent = el.parentElement
  while (parent) {
    const overflow = getComputedStyle(parent).overflowY
    if (overflow === "auto" || overflow === "scroll") return parent
    parent = parent.parentElement
  }
  return null
}

function readSidebarSettings(): ChatSidebarSettings {
  try {
    const raw = window.localStorage.getItem(SIDEBAR_SETTINGS_KEY)
    if (!raw) return DEFAULT_SIDEBAR_SETTINGS

    const parsed = JSON.parse(raw) as Partial<ChatSidebarSettings> | null
    if (!parsed || typeof parsed !== "object") return DEFAULT_SIDEBAR_SETTINGS

    return normalizeSidebarSettings(parsed)
  } catch {
    return DEFAULT_SIDEBAR_SETTINGS
  }
}

function writeSidebarSettings(settings: ChatSidebarSettings) {
  try {
    window.localStorage.setItem(SIDEBAR_SETTINGS_KEY, JSON.stringify(settings))
  } catch {
    // Sidebar settings are a convenience preference; the default view still works.
  }
}

function readExpandedCoworkerIds(): Set<number> {
  try {
    const parsed = JSON.parse(window.localStorage.getItem(EXPANDED_COWORKER_THREADS_KEY) || "[]")
    if (!Array.isArray(parsed)) return new Set()

    return new Set(parsed.filter((id): id is number => Number.isSafeInteger(id) && id > 0))
  } catch {
    // handled-error-expected: Browser storage may be unavailable or contain an invalid preference.
    return new Set()
  }
}

function writeExpandedCoworkerIds(ids: Set<number>) {
  try {
    window.localStorage.setItem(EXPANDED_COWORKER_THREADS_KEY, JSON.stringify([...ids]))
  } catch {
    // handled-error-expected: Browser storage may be unavailable; collapsed remains the safe default.
  }
}

function normalizeSidebarSettings(
  settings: Partial<ChatSidebarSettings>,
  availableChatTypes?: ChatType[],
  availableAgents?: ChatSidebarAgentOption[]
): ChatSidebarSettings {
  const availableTypes = availableChatTypes ?? []
  const agents = availableAgents ?? []
  const chatTypeAvailabilityKnown = availableChatTypes !== undefined
  const agentAvailabilityKnown = availableAgents !== undefined
  const chatTypeFeatureVisible = chatTypeAvailabilityKnown ? availableTypes.length > 1 : true
  const agentFeatureVisible = agentAvailabilityKnown ? agents.length > 1 : true
  const groupByCandidate = GROUP_BY_OPTIONS.some((option) => option.value === settings.group_by)
    ? (settings.group_by as ChatSidebarGroupBy)
    : DEFAULT_SIDEBAR_SETTINGS.group_by
  const groupBy =
    (groupByCandidate === "chat_type" && !chatTypeFeatureVisible) || (groupByCandidate === "agent" && !agentFeatureVisible)
      ? DEFAULT_SIDEBAR_SETTINGS.group_by
      : groupByCandidate
  const rawChatTypes = Array.isArray(settings.chat_types) ? settings.chat_types : DEFAULT_SIDEBAR_SETTINGS.chat_types
  const selectedChatTypes = rawChatTypes.filter(
    (value): value is ChatType => CHAT_TYPE_OPTIONS.some((option) => option.value === value) && (!chatTypeAvailabilityKnown || availableTypes.includes(value))
  )
  const chatTypes = chatTypeFeatureVisible && selectedChatTypes.length === 0 ? availableTypes : chatTypeFeatureVisible ? selectedChatTypes : []
  const sortBy = SORT_BY_OPTIONS.some((option) => option.value === settings.sort_by)
    ? (settings.sort_by as ChatSidebarSortBy)
    : DEFAULT_SIDEBAR_SETTINGS.sort_by
  const perGroup = PER_GROUP_OPTIONS.includes(settings.per_group as ChatSidebarPerGroup)
    ? (settings.per_group as ChatSidebarPerGroup)
    : DEFAULT_SIDEBAR_SETTINGS.per_group

  return {
    show_archived: settings.show_archived === true,
    group_by: groupBy,
    chat_types: chatTypes,
    sort_by: sortBy,
    show_empty_groups: groupBy === "date" ? false : settings.show_empty_groups === true,
    unread_only: settings.unread_only === true,
    per_group: perGroup
  }
}

function updateSidebarSettings(
  current: ChatSidebarSettings,
  patch: Partial<ChatSidebarSettings>,
  availableChatTypes?: ChatType[],
  availableAgents?: ChatSidebarAgentOption[]
) {
  return normalizeSidebarSettings({ ...current, ...patch }, availableChatTypes, availableAgents)
}

export function RecentChatsSidebar({
  featureFlags,
  onCloseDrawer,
  onNotice,
  onStartChat,
  prefix,
  startingChat = false,
  userPresent,
  providerAvailability
}: {
  featureFlags: Record<string, boolean>
  onCloseDrawer: () => void
  onNotice: (message: string | null) => void
  onStartChat?: (repositoryId?: number | null) => void
  prefix: string
  startingChat?: boolean
  userPresent: boolean
  providerAvailability?: Record<string, ProviderAvailability>
}) {
  const location = useLocation()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const { t } = useTranslation(["common", "chat"])
  const codingModeEnabled = featureFlags.coding_mode === true
  const localModeEnabled = featureFlags.local_mode === true
  const [collapsedSections, setCollapsedSections] = useState<Set<string>>(() => new Set())
  const [expandedCoworkerIds, setExpandedCoworkerIds] = useState<Set<number>>(readExpandedCoworkerIds)
  const [expandedCoworkerChatIds, setExpandedCoworkerChatIds] = useState<Set<number>>(() => new Set())
  const [loadedCoworkerSideChats, setLoadedCoworkerSideChats] = useState<Record<number, ChatNavRecord[]>>({})
  const [loadingMoreGroups, setLoadingMoreGroups] = useState(false)
  const [failedGroupOffset, setFailedGroupOffset] = useState<number | null>(null)
  const [loadedSections, setLoadedSections] = useState<Record<string, { chats: ChatNavRecord[]; has_more: boolean }>>({})
  const [loadingSections, setLoadingSections] = useState<Set<string>>(() => new Set())
  const [deletingChatIds, setDeletingChatIds] = useState<Set<number>>(() => new Set())
  const [creatingSideChatIds, setCreatingSideChatIds] = useState<Set<number>>(() => new Set())
  const [sidebarSettings, setSidebarSettings] = useState<ChatSidebarSettings>(readSidebarSettings)
  const [draggingOverChatId, setDraggingOverChatId] = useState<number | null>(null)
  const [openActionChatId, setOpenActionChatId] = useState<number | null>(null)
  const [hoveredChatId, setHoveredChatId] = useState<number | null>(null)
  const canHover = useMediaQuery("(hover: hover) and (pointer: fine)", true)
  const navigateTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null)
  const sidebarRootRef = useRef<HTMLDivElement>(null)
  const scrollRafRef = useRef<number | null>(null)
  const loadingCoworkerIdsRef = useRef<Set<number>>(new Set())
  const activeChatId = activeChatIdFromPath(location.pathname)
  // The route's chat id is deliberately not part of the query key or the
  // settings key: navigating between chats must not select a new cache entry,
  // refetch, or reset loaded sections. Fetches read the latest id from a ref.
  const activeChatIdRef = useRef(activeChatId)
  activeChatIdRef.current = activeChatId
  useEffect(() => {
    setOpenRecentChatId(activeChatId)
    return () => setOpenRecentChatId(null)
  }, [activeChatId])
  const sidebarQueryKey = useMemo(() => recentChatsQueryKey(sidebarSettings), [sidebarSettings])
  const chats = useQuery({
    queryKey: sidebarQueryKey,
    queryFn: () => fetchChats(sidebarSettings, activeChatIdRef.current),
    enabled: userPresent,
    staleTime: 30_000
  })
  const settingsKey = useMemo(() => JSON.stringify(sidebarSettings), [sidebarSettings])
  const sections = useMemo(() => chatSectionsFromPayload(chats.data?.groups || [], loadedSections), [chats.data?.groups, loadedSections])

  useEffect(() => {
    writeExpandedCoworkerIds(expandedCoworkerIds)
  }, [expandedCoworkerIds])

  const loadCoworkerSideChats = useCallback(
    (coworkerId: number, mainChat: ChatNavRecord) => {
      const path = mainChat.agent_appearance?.side_chat_action_path
      if (!path || loadedCoworkerSideChats[coworkerId] !== undefined || loadingCoworkerIdsRef.current.has(coworkerId)) return

      loadingCoworkerIdsRef.current.add(coworkerId)
      void fetchCoworkerChatsFromAction(path)
        .then(({ chats: linkedChats }) => {
          setLoadedCoworkerSideChats((current) => ({
            ...current,
            [coworkerId]: linkedChats
              .filter((link) => link.role === "side")
              .map((link) => ({
                ...mainChat,
                id: link.id,
                title: link.title,
                title_pending: link.title == null,
                pinned: false,
                chat_path: link.path,
                unread: false,
                agent_appearance: mainChat.agent_appearance ? { ...mainChat.agent_appearance, coworker_chat_role: "side" } : undefined
              }))
          }))
        })
        .catch((error) => onNotice(error instanceof ApiError && error.message ? error.message : t("chat:unable_to_load_chats")))
        .finally(() => loadingCoworkerIdsRef.current.delete(coworkerId))
    },
    [loadedCoworkerSideChats, onNotice, t]
  )

  useEffect(() => {
    sections.forEach((section) => {
      section.chats.forEach((chat) => {
        const coworkerId = chat.agent_appearance?.coworker_id
        if (chat.agent_appearance?.coworker_chat_role === "main" && coworkerId != null && expandedCoworkerIds.has(coworkerId)) {
          loadCoworkerSideChats(coworkerId, chat)
        }
      })
    })
  }, [expandedCoworkerIds, loadCoworkerSideChats, sections])

  function toggleCoworker(coworkerId: number, mainChat: ChatNavRecord) {
    if (!expandedCoworkerIds.has(coworkerId)) loadCoworkerSideChats(coworkerId, mainChat)
    setExpandedCoworkerIds((current) => toggleSetValue(current, coworkerId))
  }
  const canLoadMoreGroups = Boolean(chats.data?.groups_has_more && chats.data.groups_next_offset != null)
  const availableChatTypes = useMemo(() => chats.data?.available_chat_types ?? [], [chats.data?.available_chat_types])
  const availableChatTypesKey = availableChatTypes.join(",")
  const availableAgents = useMemo(() => chats.data?.available_agents ?? [], [chats.data?.available_agents])
  const availableAgentsKey = availableAgents.map((agent) => agent.value).join(",")
  const chatTypeFeatureVisible = availableChatTypes.length > 1
  const agentFeatureVisible = availableAgents.length > 1

  useEffect(() => {
    if (!chats.data) return

    setSidebarSettings((current) => {
      const normalized = normalizeSidebarSettings(current, availableChatTypes, availableAgents)
      return JSON.stringify(normalized) === JSON.stringify(current) ? current : normalized
    })
  }, [availableAgents, availableAgentsKey, availableChatTypes, availableChatTypesKey, chats.data])

  useEffect(() => {
    writeSidebarSettings(sidebarSettings)
    setLoadedSections({})
    setLoadingSections(new Set())
    setLoadingMoreGroups(false)
    setFailedGroupOffset(null)
  }, [settingsKey])

  useEffect(() => {
    setFailedGroupOffset(null)
  }, [chats.dataUpdatedAt])

  // In unread-only mode the previously open chat leaves the list once it is
  // read, patched locally rather than by refetching.
  const previousActiveChatIdRef = useRef<number | null>(activeChatId)
  useEffect(() => {
    const previous = previousActiveChatIdRef.current
    previousActiveChatIdRef.current = activeChatId
    if (previous == null || previous === activeChatId || !sidebarSettings.unread_only) return

    const cached = queryClient.getQueryData<ChatsIndexPayload>(sidebarQueryKey)
    const stillUnread = cached?.groups.some((group) => group.chats.some((chat) => chat.id === previous && chat.unread))
    if (stillUnread) return

    queryClient.setQueryData<ChatsIndexPayload>(
      sidebarQueryKey,
      (current) => current && { ...current, groups: current.groups.map((group) => ({ ...group, chats: group.chats.filter((chat) => chat.id !== previous) })) }
    )
    setLoadedSections((current) => {
      const next: Record<string, { chats: ChatNavRecord[]; has_more: boolean }> = {}
      Object.entries(current).forEach(([key, value]) => {
        next[key] = { ...value, chats: value.chats.filter((chat) => chat.id !== previous) }
      })
      return next
    })
  }, [activeChatId, queryClient, sidebarQueryKey, sidebarSettings.unread_only])

  const loadMoreGroups = useCallback(
    (force = false) => {
      const nextOffset = chats.data?.groups_next_offset
      if (!chats.data?.groups_has_more || nextOffset == null || loadingMoreGroups) return
      if (!force && failedGroupOffset === nextOffset) return

      setLoadingMoreGroups(true)
      void fetchChatGroupsPage(sidebarSettings, nextOffset, activeChatId)
        .then((payload) => {
          setFailedGroupOffset(null)
          queryClient.setQueryData<ChatsIndexPayload>(sidebarQueryKey, (current) =>
            current
              ? {
                  ...current,
                  groups: appendUniqueChatGroups(current.groups, payload.groups),
                  groups_has_more: payload.groups_has_more,
                  groups_next_offset: payload.groups_next_offset
                }
              : current
          )
        })
        .catch(() => {
          setFailedGroupOffset(nextOffset)
        })
        .finally(() => {
          setLoadingMoreGroups(false)
        })
    },
    [activeChatId, chats.data, failedGroupOffset, loadingMoreGroups, queryClient, sidebarQueryKey, sidebarSettings]
  )

  useEffect(() => {
    const root = sidebarRootRef.current
    const container = root ? findScrollParent(root) : null
    if (!container || !canLoadMoreGroups) return

    let frame: number | null = null
    const maybeLoadMoreGroups = (force = false) => {
      if (frame !== null) return
      frame = requestAnimationFrame(() => {
        frame = null
        if (container.scrollHeight - container.scrollTop - container.clientHeight <= 320) loadMoreGroups(force)
      })
    }

    maybeLoadMoreGroups()
    const handleScroll = () => maybeLoadMoreGroups(true)
    container.addEventListener("scroll", handleScroll, { passive: true })
    return () => {
      container.removeEventListener("scroll", handleScroll)
      if (frame !== null) cancelAnimationFrame(frame)
    }
  }, [canLoadMoreGroups, chats.data?.groups_next_offset, failedGroupOffset, loadMoreGroups, loadingMoreGroups, settingsKey])

  function showLess(key: string) {
    setLoadedSections((current) => {
      const next = { ...current }
      delete next[key]
      return next
    })
  }

  function toggleCollapsedSection(key: string) {
    setCollapsedSections((current) => {
      const next = new Set(current)
      if (next.has(key)) {
        next.delete(key)
      } else {
        next.add(key)
      }
      return next
    })
  }

  function showMore(section: ChatSection) {
    const beforeChat = section.chats[section.chats.length - 1]
    if (!beforeChat || loadingSections.has(section.key)) return

    setLoadingSections((current) => new Set(current).add(section.key))
    void fetchMoreChatsForGroup(section, beforeChat.id, sidebarSettings, activeChatId)
      .then((payload) => {
        setLoadedSections((current) => {
          const existing = current[section.key]
          const existingIds = new Set([...section.chats.map((chat) => chat.id), ...(existing?.chats.map((chat) => chat.id) || [])])
          const nextChats = payload.chats.filter((chat) => !existingIds.has(chat.id))

          return {
            ...current,
            [section.key]: {
              chats: [...(existing?.chats || []), ...nextChats],
              has_more: payload.has_more
            }
          }
        })
      })
      .finally(() => {
        setLoadingSections((current) => {
          const next = new Set(current)
          next.delete(section.key)
          return next
        })
      })
  }

  const unarchive = useMutation({
    mutationFn: unarchiveChat,
    onSuccess: ({ chat }) => {
      setLoadedSections({})
      setLoadedCoworkerSideChats({})
      refreshRecentChats(queryClient)
      queryClient.removeQueries({ queryKey: ["chats", String(chat.id)] })
      navigate(withRoutePrefix(chat.chat_path, prefix))
      onCloseDrawer()
    },
    onError: (error) => onNotice(error instanceof ApiError && error.message ? error.message : t("chat:unable_to_unarchive"))
  })

  function deleteRecentChat(chat: ChatNavRecord) {
    if (deletingChatIds.has(chat.id)) return

    setDeletingChatIds((current) => new Set(current).add(chat.id))
    void deleteChat(chat.id)
      .then(() => {
        if (sidebarSettings.show_archived) {
          setLoadedSections({})
          refreshRecentChats(queryClient)
        } else {
          removeChatFromRecentLists(chat.id)
        }
        queryClient.removeQueries({ queryKey: ["chats", String(chat.id)] })
        onNotice(t("chat:chat_archived"))
        if (chat.id === activeChatId) navigate(`${prefix}/dashboard/jobs`)
      })
      .catch((error) => {
        onNotice(error instanceof ApiError && error.message ? error.message : t("chat:unable_to_archive"))
      })
      .finally(() => {
        setDeletingChatIds((current) => {
          const next = new Set(current)
          next.delete(chat.id)
          return next
        })
      })
  }

  function createSideChat(chat: ChatNavRecord) {
    const path = chat.agent_appearance?.side_chat_action_path
    if (!path || creatingSideChatIds.has(chat.id)) return
    setCreatingSideChatIds((current) => new Set(current).add(chat.id))
    void createChatFromAction(path)
      .then((payload) => {
        refreshRecentChats(queryClient)
        navigate(withRoutePrefix(payload.chat_path, prefix))
        onCloseDrawer()
      })
      .catch((error) => onNotice(error instanceof ApiError && error.message ? error.message : t("chat:unable_to_create_side_chat")))
      .finally(() => {
        setCreatingSideChatIds((current) => {
          const next = new Set(current)
          next.delete(chat.id)
          return next
        })
      })
  }

  function togglePin(chat: ChatNavRecord) {
    void updateChatPinned(chat.id, !chat.pinned)
      .then((payload) => {
        onNotice(null)
        updateRecentChatCache(queryClient, payload.chat)
      })
      .catch(() => {
        onNotice(t("chat:unable_to_update_pin"))
      })
  }

  function removeChatFromRecentLists(chatId: number) {
    removeRecentChatFromCache(queryClient, chatId)
    removeChatFromLoadedSections(chatId)
  }

  function removeChatFromLoadedSections(chatId: number) {
    setLoadedSections((current) => {
      const next: Record<string, { chats: ChatNavRecord[]; has_more: boolean }> = {}
      Object.entries(current).forEach(([key, value]) => {
        next[key] = { ...value, chats: value.chats.filter((chat) => chat.id !== chatId) }
      })
      return next
    })
  }

  useEffect(() => {
    return () => {
      if (navigateTimerRef.current !== null) clearTimeout(navigateTimerRef.current)
      if (scrollRafRef.current !== null) cancelAnimationFrame(scrollRafRef.current)
    }
  }, [])

  if (!userPresent) return null

  return (
    <div
      className="px-3 pb-4"
      onDragEnd={() => {
        if (scrollRafRef.current !== null) cancelAnimationFrame(scrollRafRef.current)
        scrollRafRef.current = null
      }}
      onDragLeave={(e) => {
        if (e.currentTarget.contains(e.relatedTarget as Node | null)) return
        if (scrollRafRef.current !== null) cancelAnimationFrame(scrollRafRef.current)
        scrollRafRef.current = null
      }}
      onDragOver={(e) => {
        e.preventDefault()
        const container = findScrollParent(e.currentTarget)
        if (!container) return
        const rect = container.getBoundingClientRect()
        const relY = e.clientY - rect.top
        if (scrollRafRef.current !== null) {
          cancelAnimationFrame(scrollRafRef.current)
          scrollRafRef.current = null
        }
        if (relY < 60) {
          const scrollUp = () => {
            container.scrollBy(0, -8)
            scrollRafRef.current = requestAnimationFrame(scrollUp)
          }
          scrollRafRef.current = requestAnimationFrame(scrollUp)
        } else if (relY > rect.height - 60) {
          const scrollDown = () => {
            container.scrollBy(0, 8)
            scrollRafRef.current = requestAnimationFrame(scrollDown)
          }
          scrollRafRef.current = requestAnimationFrame(scrollDown)
        }
      }}
      ref={sidebarRootRef}
    >
      <div className="mb-2 flex items-center justify-between gap-2 px-2">
        <div className="min-w-0 text-2xs font-semibold uppercase tracking-normal text-gray-500 dark:text-gray-400">{t("nav:recent_chats_aria")}</div>
        <div className={RECENT_CHAT_ACTION_SLOT_CLASS} data-testid="recent-chat-header-action-slot">
          <RecentChatsSettingsMenu
            agentFeatureVisible={agentFeatureVisible}
            availableAgents={availableAgents}
            availableChatTypes={availableChatTypes}
            chatTypeFeatureVisible={chatTypeFeatureVisible}
            settings={sidebarSettings}
            setSettings={setSidebarSettings}
          />
        </div>
      </div>
      <nav aria-label={t("nav:recent_chats_aria")} className="space-y-4">
        {sections.map((section) => {
          const collapsed = collapsedSections.has(section.key)
          const loaded = loadedSections[section.key]
          const loading = loadingSections.has(section.key)
          const visibleChats = collapsed ? [] : section.chats.filter((chat) => chat.archived_at || chat.agent_appearance?.coworker_chat_role !== "side")
          const canShowMore = !collapsed && section.has_more
          const canShowLess = !collapsed && Boolean(loaded)
          const quickStartRepositoryId = section.group_by === "repository" ? section.repository_id : undefined
          const showQuickStart = section.group_by === "repository" && Boolean(onStartChat)
          const groupJobSummary = rollupJobSummaries(section.chats)

          return (
            <section className="space-y-1" key={section.key}>
              <h2 className="flex min-w-0 items-center gap-1 pr-2">
                <button
                  aria-expanded={!collapsed}
                  className="flex min-w-0 flex-1 items-center gap-1 rounded px-2 py-1 text-left text-2xs font-semibold uppercase tracking-normal text-gray-500 hover:bg-gray-100 hover:text-brand dark:text-gray-400 dark:hover:bg-gray-800"
                  onClick={() => toggleCollapsedSection(section.key)}
                  type="button"
                >
                  <ChevronDownIcon className={collapsed ? "-rotate-90" : ""} />
                  <span className="min-w-0 flex-1 truncate">{section.label}</span>
                  {collapsed && (groupJobSummary.active_count > 0 || groupJobSummary.outcome) ? <JobStateMarkers summary={groupJobSummary} /> : null}
                </button>
                <div className={RECENT_CHAT_ACTION_SLOT_CLASS} data-testid="recent-chat-header-action-slot">
                  {showQuickStart ? (
                    <button
                      aria-label={t("nav:recent_chats_new_in", { group: section.label })}
                      className={RECENT_CHATS_ICON_BUTTON_CLASS}
                      disabled={startingChat}
                      onClick={() => onStartChat?.(quickStartRepositoryId)}
                      title={t("nav:recent_chats_new_in", { group: section.label })}
                      type="button"
                    >
                      <PlusIcon />
                    </button>
                  ) : null}
                </div>
              </h2>
              <div className="space-y-0.5">
                {visibleChats.map((chat) => {
                  const active = chat.id === activeChatId
                  const unread = chat.unread && !active
                  const title = sidebarChatTitle(chat, t("chat:new_title"))
                  const coworkerId = chat.agent_appearance?.coworker_id
                  const isCoworkerMain = chat.agent_appearance?.coworker_chat_role === "main" && coworkerId != null
                  const payloadSideChats = isCoworkerMain
                    ? section.chats.filter(
                        (candidate) =>
                          !candidate.archived_at &&
                          candidate.agent_appearance?.coworker_chat_role === "side" &&
                          candidate.agent_appearance.coworker_id === coworkerId
                      )
                    : []
                  const sideChats = isCoworkerMain ? uniqueChats([...payloadSideChats, ...(loadedCoworkerSideChats[coworkerId] || [])]) : []
                  const expanded = isCoworkerMain && expandedCoworkerIds.has(coworkerId)
                  const showAllSideChats = isCoworkerMain && expandedCoworkerChatIds.has(coworkerId)
                  const visibleSideChats = expanded ? sideChats.slice(0, showAllSideChats ? undefined : sidebarSettings.per_group) : []
                  return (
                    <Fragment key={chat.id}>
                      <div
                        className={`group/recent-chat relative flex min-w-0 items-center rounded ${chat.archived_at ? "flex-col" : ""}${draggingOverChatId === chat.id ? " animate-drag-blink dark:animate-drag-blink-dark" : ""}`}
                        onMouseEnter={() => setHoveredChatId(chat.id)}
                        onMouseLeave={() => setHoveredChatId((current) => (current === chat.id ? null : current))}
                        onDragEnter={(e) => {
                          e.preventDefault()
                          if (chat.archived_at || draggingOverChatId === chat.id) return
                          if (navigateTimerRef.current !== null) clearTimeout(navigateTimerRef.current)
                          setDraggingOverChatId(chat.id)
                          navigateTimerRef.current = setTimeout(() => {
                            navigate(withRoutePrefix(chat.chat_path, prefix))
                            onCloseDrawer()
                            setDraggingOverChatId(null)
                          }, 1000)
                        }}
                        onDragLeave={(e) => {
                          if (e.currentTarget.contains(e.relatedTarget as Node | null)) return
                          if (navigateTimerRef.current !== null) clearTimeout(navigateTimerRef.current)
                          setDraggingOverChatId(null)
                        }}
                        onDragOver={(e) => e.preventDefault()}
                      >
                        {isCoworkerMain ? (
                          <button
                            aria-expanded={expanded}
                            aria-label={t(expanded ? "nav:collapse_coworker_chats" : "nav:expand_coworker_chats", { name: chat.agent_appearance?.name })}
                            className="absolute left-1 z-10 inline-flex h-6 w-5 items-center justify-center rounded text-gray-500 hover:bg-gray-100 hover:text-brand dark:text-gray-400 dark:hover:bg-gray-800"
                            onClick={() => toggleCoworker(coworkerId, chat)}
                            type="button"
                          >
                            <ChevronDownIcon className={expanded ? "" : "-rotate-90"} />
                          </button>
                        ) : null}
                        <Link
                          aria-disabled={Boolean(chat.archived_at)}
                          aria-label={title}
                          className={`${recentChatLinkClass(active)} ${isCoworkerMain ? "pl-7 pr-16" : ""} ${chat.archived_at ? "cursor-default opacity-60" : ""}`}
                          onClick={(event) => {
                            if (chat.archived_at) {
                              event.preventDefault()
                              return
                            }
                            onCloseDrawer()
                          }}
                          title={title}
                          to={withRoutePrefix(chat.chat_path, prefix)}
                        >
                          {unread ? (
                            <span
                              aria-label={t("chat:unread_indicator")}
                              className="h-2 w-2 shrink-0 rounded-full bg-brand"
                              data-testid="recent-chat-unread-indicator"
                              role="img"
                            />
                          ) : null}
                          {chat.agent_appearance ? (
                            <Avatar
                              avatarUrl={chat.agent_appearance.avatar_url}
                              avatarKey={chat.agent_appearance.avatar_key}
                              accentHex={chat.agent_appearance.accent_hex}
                              name={chat.agent_appearance.name}
                              size="xs"
                            />
                          ) : null}
                          <ChatModeIcon codingModeEnabled={codingModeEnabled} localModeEnabled={localModeEnabled} mode={chat.mode} />
                          {chat.conversation_kind === "group" ? (
                            <span className="contents" data-testid="group-chat-icon">
                              <TeamIcon className="mt-0.5 h-3.5 w-3.5 shrink-0 text-purple-500 dark:text-purple-400" />
                            </span>
                          ) : null}
                          {chat.pinned ? <PinIcon className="mt-0.5 h-3.5 w-3.5 shrink-0 text-brand" /> : null}
                          <ProviderAvailabilityWarning
                            availability={
                              chat.provider_availability ?? (chat.effective_chat_provider ? providerAvailability?.[chat.effective_chat_provider] : undefined)
                            }
                            className="mt-0.5"
                          />
                          <span className={`min-w-0 flex-1 truncate ${unread ? "font-semibold text-text-primary" : "font-medium text-text-muted"}`}>
                            {title}
                          </span>
                          {!chat.archived_at && (
                            <span
                              className={`${RECENT_CHAT_MARKER_SLOT_CLASS} ${canHover ? "h-6 min-w-6 justify-end pr-[0.3125rem]" : "h-6 min-w-6 justify-center"} group-hover/recent-chat:invisible ${openActionChatId === chat.id ? "invisible" : ""}`}
                              data-testid="recent-chat-marker-slot"
                            >
                              <IndicatorPopover canHover={canHover} chat={chat} prefix={prefix} rowHovered={hoveredChatId === chat.id}>
                                <span className="flex items-center gap-1">
                                  <RecentChatActivityMarker active={Boolean(chat.turn_in_flight || chat.agent_busy)} />
                                  <JobStateMarkers summary={chat.job_summary} />
                                  {chat.active_goal && (chat.active_goal.status === "active" || chat.active_goal.status === "paused") ? (
                                    <span
                                      className={`${RECENT_CHAT_MARKER_CELL_CLASS} ${chat.active_goal.status === "paused" ? "text-amber-500 opacity-60 dark:text-amber-400" : "text-emerald-600 dark:text-emerald-400"}`}
                                      data-testid="chat-goal-marker"
                                    >
                                      <TargetIcon className="h-3.5 w-3.5" />
                                    </span>
                                  ) : null}
                                  {(chat.pending_proposal_count ?? 0) > 0 && (
                                    <span className={RECENT_CHAT_MARKER_CELL_CLASS}>
                                      <span className="h-2 w-2 rounded-full bg-amber-400 dark:bg-amber-500" />
                                    </span>
                                  )}
                                  {chat.coding_checkout_uncommitted && (
                                    <span className={RECENT_CHAT_MARKER_CELL_CLASS}>
                                      <span className="h-2 w-2 rounded-full bg-amber-500 dark:bg-amber-400" />
                                    </span>
                                  )}
                                  {(chat.scratchpad_items_count ?? 0) > 0 && (
                                    <span className={RECENT_CHAT_MARKER_CELL_CLASS}>
                                      <span className="h-2 w-2 rounded-full bg-teal-500 dark:bg-teal-400" />
                                    </span>
                                  )}
                                </span>
                              </IndicatorPopover>
                            </span>
                          )}
                        </Link>
                        {!chat.archived_at && chat.agent_appearance?.coworker_chat_role === "main" ? (
                          <button
                            aria-label={t("nav:new_coworker_side_chat", { name: chat.agent_appearance.name })}
                            className={`${RECENT_CHATS_ICON_BUTTON_CLASS} absolute right-2 top-1/2 z-10 -translate-y-1/2`}
                            disabled={creatingSideChatIds.has(chat.id)}
                            onClick={() => createSideChat(chat)}
                            type="button"
                          >
                            <PlusIcon />
                          </button>
                        ) : null}
                        {chat.archived_at ? (
                          <div className="flex w-full flex-wrap items-center justify-between gap-x-1 px-2 pb-1 text-xs">
                            <span className="text-text-muted">{t("chat:archived")}</span>
                            {canArchiveChat(chat) && (
                              <button
                                className="rounded px-2 py-1 font-medium text-brand hover:bg-surface-muted"
                                disabled={unarchive.isPending}
                                onClick={() => unarchive.mutate(chat.id)}
                                type="button"
                              >
                                {t("chat:unarchive")}
                              </button>
                            )}
                          </div>
                        ) : (
                          <RecentChatActionsMenu
                            chat={chat}
                            coworkerMain={isCoworkerMain}
                            deleteDisabled={deletingChatIds.has(chat.id)}
                            onDelete={() => deleteRecentChat(chat)}
                            onNotice={onNotice}
                            onTogglePin={() => togglePin(chat)}
                            open={openActionChatId === chat.id}
                            search={location.search}
                            setOpen={(nextOpen) => {
                              setOpenActionChatId((current) => {
                                const open = typeof nextOpen === "function" ? nextOpen(current === chat.id) : nextOpen
                                return open ? chat.id : current === chat.id ? null : current
                              })
                            }}
                          />
                        )}
                      </div>
                      {visibleSideChats.map((sideChat) => (
                        <CoworkerSideChatRow
                          activeChatId={activeChatId}
                          chat={sideChat}
                          codingModeEnabled={codingModeEnabled}
                          key={sideChat.id}
                          localModeEnabled={localModeEnabled}
                          onCloseDrawer={onCloseDrawer}
                          prefix={prefix}
                          providerAvailability={providerAvailability}
                        />
                      ))}
                      {expanded && sideChats.length > sidebarSettings.per_group ? (
                        <div className="ml-8 flex gap-1">
                          {!showAllSideChats ? (
                            <button
                              aria-label={t("nav:show_more_coworker_chats", { name: chat.agent_appearance?.name })}
                              className="whitespace-nowrap rounded px-2 py-1 text-xs font-medium text-gray-500 hover:bg-gray-100 hover:text-brand dark:text-gray-400 dark:hover:bg-gray-800"
                              onClick={() => setExpandedCoworkerChatIds((current) => new Set(current).add(coworkerId))}
                              type="button"
                            >
                              {t("nav:more_coworker_chats")}
                            </button>
                          ) : (
                            <button
                              aria-label={t("nav:show_less_coworker_chats", { name: chat.agent_appearance?.name })}
                              className="whitespace-nowrap rounded px-2 py-1 text-xs font-medium text-gray-500 hover:bg-gray-100 hover:text-brand dark:text-gray-400 dark:hover:bg-gray-800"
                              onClick={() =>
                                setExpandedCoworkerChatIds((current) => {
                                  const next = new Set(current)
                                  next.delete(coworkerId)
                                  return next
                                })
                              }
                              type="button"
                            >
                              {t("nav:fewer_coworker_chats")}
                            </button>
                          )}
                        </div>
                      ) : null}
                    </Fragment>
                  )
                })}
              </div>
              {canShowMore || canShowLess ? (
                <div className="ml-6 flex flex-wrap gap-1">
                  {canShowMore ? (
                    <button
                      className="rounded px-2 py-1 text-xs font-medium text-gray-500 hover:bg-gray-100 hover:text-brand disabled:cursor-not-allowed disabled:text-gray-300 dark:text-gray-400 dark:hover:bg-gray-800"
                      disabled={loading}
                      onClick={() => showMore(section)}
                      type="button"
                    >
                      {loading ? t("common:loading") : t("common:show_more")}
                    </button>
                  ) : null}
                  {canShowLess ? (
                    <button
                      className="rounded px-2 py-1 text-xs font-medium text-gray-500 hover:bg-gray-100 hover:text-brand dark:text-gray-400 dark:hover:bg-gray-800"
                      onClick={() => showLess(section.key)}
                      type="button"
                    >
                      {t("common:show_less")}
                    </button>
                  ) : null}
                </div>
              ) : null}
            </section>
          )
        })}
      </nav>
    </div>
  )
}

function toggleSetValue<T>(current: Set<T>, value: T) {
  const next = new Set(current)
  if (next.has(value)) next.delete(value)
  else next.add(value)
  return next
}

function uniqueChats(chats: ChatNavRecord[]) {
  const seen = new Set<number>()
  return chats.filter((chat) => !seen.has(chat.id) && Boolean(seen.add(chat.id)))
}

function CoworkerSideChatRow({
  activeChatId,
  chat,
  codingModeEnabled,
  localModeEnabled,
  onCloseDrawer,
  prefix,
  providerAvailability
}: {
  activeChatId: number | null
  chat: ChatNavRecord
  codingModeEnabled: boolean
  localModeEnabled: boolean
  onCloseDrawer: () => void
  prefix: string
  providerAvailability?: Record<string, ProviderAvailability>
}) {
  const { t } = useTranslation(["chat"])
  const active = chat.id === activeChatId
  const unread = chat.unread && !active
  const title = sidebarChatTitle(chat, t("chat:new_title"))
  return (
    <div className="group/recent-chat relative ml-6 flex min-w-0 items-center rounded" data-testid="coworker-side-chat-row">
      <Link className={recentChatLinkClass(active)} onClick={onCloseDrawer} title={title} to={withRoutePrefix(chat.chat_path, prefix)}>
        {unread ? <span aria-label={t("chat:unread_indicator")} className="h-2 w-2 shrink-0 rounded-full bg-brand" role="img" /> : null}
        <ChatModeIcon codingModeEnabled={codingModeEnabled} localModeEnabled={localModeEnabled} mode={chat.mode} />
        {chat.pinned ? <PinIcon className="mt-0.5 h-3.5 w-3.5 shrink-0 text-brand" /> : null}
        <ProviderAvailabilityWarning
          availability={chat.provider_availability ?? (chat.effective_chat_provider ? providerAvailability?.[chat.effective_chat_provider] : undefined)}
          className="mt-0.5"
        />
        <span className={`min-w-0 flex-1 truncate ${unread ? "font-semibold text-text-primary" : "font-medium text-text-muted"}`}>{title}</span>
        <RecentChatActivityMarker active={Boolean(chat.turn_in_flight || chat.agent_busy)} />
      </Link>
    </div>
  )
}

function appendUniqueChatGroups(current: ChatGroupRecord[], incoming: ChatGroupRecord[]) {
  const existingKeys = new Set(current.map((group) => group.key))
  return [...current, ...incoming.filter((group) => !existingKeys.has(group.key))]
}

function RecentChatsSettingsMenu({
  agentFeatureVisible,
  availableAgents,
  availableChatTypes,
  chatTypeFeatureVisible,
  settings,
  setSettings
}: {
  agentFeatureVisible: boolean
  availableAgents: ChatSidebarAgentOption[]
  availableChatTypes: ChatType[]
  chatTypeFeatureVisible: boolean
  settings: ChatSidebarSettings
  setSettings: (updater: (current: ChatSidebarSettings) => ChatSidebarSettings) => void
}) {
  const { t } = useTranslation("nav")
  const [open, setOpen] = useState(false)
  const [submenu, setSubmenu] = useState<"root" | "chat_type" | "group_by" | "sort_by" | "per_group">("root")
  const isDesktop = useMediaQuery("(min-width: 1024px)", true)
  const { floatingStyles, refs: floatingRefs } = useFloating({
    middleware: [offset(8), flip({ fallbackPlacements: ["right-end", "left-start", "left-end"] }), shift({ padding: 8 })],
    placement: "right-start",
    whileElementsMounted: autoUpdate
  })
  const menuRef = useDismissiblePopup<HTMLDivElement>(open, () => {
    setOpen(false)
    setSubmenu("root")
  }, [floatingRefs.floating])
  const referenceRef = useMergeRefs([menuRef, floatingRefs.setReference])
  const visibleGroupByOptions = useMemo(
    () =>
      GROUP_BY_OPTIONS.filter((option) => {
        if (option.value === "chat_type") return chatTypeFeatureVisible
        if (option.value === "agent") return agentFeatureVisible
        return true
      }),
    [agentFeatureVisible, chatTypeFeatureVisible]
  )
  const visibleChatTypeOptions = useMemo(() => CHAT_TYPE_OPTIONS.filter((option) => availableChatTypes.includes(option.value)), [availableChatTypes])
  const groupByLabel = optionLabel(visibleGroupByOptions, settings.group_by, t)
  const chatTypeLabel =
    settings.chat_types.length === availableChatTypes.length
      ? t("recent_chats_options.all")
      : settings.chat_types.map((value) => optionLabel(CHAT_TYPE_OPTIONS, value, t)).join(", ")
  const sortByLabel = optionLabel(SORT_BY_OPTIONS, settings.sort_by, t)
  const localizedGroupByOptions = localizeOptions(visibleGroupByOptions, t)
  const localizedChatTypeOptions = localizeOptions(visibleChatTypeOptions, t)
  const localizedSortByOptions = localizeOptions(SORT_BY_OPTIONS, t)

  function apply(patch: Partial<ChatSidebarSettings>) {
    setSettings((current) => updateSidebarSettings(current, patch, availableChatTypes, availableAgents))
  }

  function toggleChatType(chatType: ChatType) {
    const selected = settings.chat_types.includes(chatType) ? settings.chat_types.filter((value) => value !== chatType) : [...settings.chat_types, chatType]
    apply({ chat_types: selected })
  }

  function closeMenu() {
    setOpen(false)
    setSubmenu("root")
  }

  return (
    <div className="relative" ref={referenceRef}>
      <button
        aria-expanded={open}
        aria-label={t("recent_chats_settings")}
        className={RECENT_CHATS_ICON_BUTTON_CLASS}
        onClick={() => setOpen((value) => !value)}
        title={t("recent_chats_settings")}
        type="button"
      >
        <SettingsSlidersIcon />
      </button>
      {open ? (
        <FloatingPortal>
          <div
            className={surfaceClasses(
              "raised",
              "none",
              isDesktop
                ? "z-40 w-64 py-1 text-sm shadow-lg"
                : "fixed inset-0 z-50 h-dvh w-screen overflow-y-auto !rounded-none !border-0 py-3 text-sm shadow-lg"
            )}
            data-testid="recent-chats-settings-menu"
            ref={floatingRefs.setFloating}
            style={isDesktop ? floatingStyles : undefined}
          >
            {isDesktop ? null : (
              <div className="mb-2 flex items-center justify-between border-b border-border px-4 pb-3">
                <div className="font-semibold text-text-primary">{t("recent_chats_settings")}</div>
                <button aria-label={t("recent_chats_settings_close")} className={SIDEBAR_DIALOG_CLOSE_CLASS} onClick={closeMenu} type="button">
                  <CloseIcon />
                </button>
              </div>
            )}
            <div className={isDesktop ? undefined : "mx-auto w-full max-w-md"}>
              {submenu === "root" ? (
                <>
                  <button
                    aria-checked={settings.show_archived}
                    className={`${SIDEBAR_MENU_ROW_CLASS} justify-between`}
                    onClick={() => apply({ show_archived: !settings.show_archived })}
                    role="switch"
                    type="button"
                  >
                    <span>{t("recent_chats_show_archived")}</span>
                    <span className={`h-5 w-9 rounded-full p-0.5 ${settings.show_archived ? "bg-brand" : "bg-border"}`}>
                      <span className={`block h-4 w-4 rounded-full bg-white transition-transform ${settings.show_archived ? "translate-x-4" : ""}`} />
                    </span>
                  </button>
                  {chatTypeFeatureVisible ? (
                    <SettingsParentRow current={chatTypeLabel} label={t("recent_chats_options.chat_type_label")} onClick={() => setSubmenu("chat_type")} />
                  ) : null}
                  <SettingsParentRow current={groupByLabel} label={t("recent_chats_options.group_by_label")} onClick={() => setSubmenu("group_by")} />
                  <SettingsParentRow current={sortByLabel} label={t("recent_chats_options.sort_by_label")} onClick={() => setSubmenu("sort_by")} />
                  <button
                    className={`${SIDEBAR_MENU_ROW_CLASS} justify-between`}
                    onClick={() => apply({ unread_only: !settings.unread_only })}
                    role="switch"
                    aria-checked={settings.unread_only}
                    type="button"
                  >
                    <span>{t("recent_chats_unread_only")}</span>
                    <span className={`h-5 w-9 rounded-full p-0.5 ${settings.unread_only ? "bg-brand" : "bg-border"}`}>
                      <span className={`block h-4 w-4 rounded-full bg-white transition-transform ${settings.unread_only ? "translate-x-4" : ""}`} />
                    </span>
                  </button>
                  {settings.group_by !== "date" ? (
                    <button
                      className={`${SIDEBAR_MENU_ROW_CLASS} justify-between`}
                      onClick={() => apply({ show_empty_groups: !settings.show_empty_groups })}
                      role="switch"
                      aria-checked={settings.show_empty_groups}
                      type="button"
                    >
                      <span>{t("recent_chats_show_empty_groups")}</span>
                      <span className={`h-5 w-9 rounded-full p-0.5 ${settings.show_empty_groups ? "bg-brand" : "bg-border"}`}>
                        <span className={`block h-4 w-4 rounded-full bg-white transition-transform ${settings.show_empty_groups ? "translate-x-4" : ""}`} />
                      </span>
                    </button>
                  ) : null}
                  <SettingsParentRow
                    current={String(settings.per_group)}
                    label={t("recent_chats_options.per_group_label")}
                    onClick={() => setSubmenu("per_group")}
                  />
                </>
              ) : null}
              {submenu === "group_by" ? (
                <SettingsOptionList
                  label={t("recent_chats_options.group_by_label")}
                  onBack={() => setSubmenu("root")}
                  onSelect={(value) => apply({ group_by: value as ChatSidebarGroupBy })}
                  options={localizedGroupByOptions}
                  value={settings.group_by}
                />
              ) : null}
              {submenu === "chat_type" ? (
                <SettingsCheckboxList
                  label={t("recent_chats_options.chat_type_label")}
                  onBack={() => setSubmenu("root")}
                  onToggle={toggleChatType}
                  options={localizedChatTypeOptions}
                  values={settings.chat_types}
                />
              ) : null}
              {submenu === "sort_by" ? (
                <SettingsOptionList
                  label={t("recent_chats_options.sort_by_label")}
                  onBack={() => setSubmenu("root")}
                  onSelect={(value) => apply({ sort_by: value as ChatSidebarSortBy })}
                  options={localizedSortByOptions}
                  value={settings.sort_by}
                />
              ) : null}
              {submenu === "per_group" ? (
                <SettingsOptionList
                  label={t("recent_chats_options.per_group_label")}
                  onBack={() => setSubmenu("root")}
                  onSelect={(value) => apply({ per_group: Number(value) as ChatSidebarPerGroup })}
                  options={PER_GROUP_OPTIONS.map((value) => ({ value: String(value), label: String(value) }))}
                  value={String(settings.per_group)}
                />
              ) : null}
            </div>
          </div>
        </FloatingPortal>
      ) : null}
    </div>
  )
}

function SettingsParentRow({ current, label, onClick }: { current: string; label: string; onClick: () => void }) {
  return (
    <button className={SIDEBAR_MENU_ROW_CLASS} onClick={onClick} type="button">
      <span className="min-w-0 flex-1">{label}</span>
      <span className="truncate text-xs text-text-secondary">{current}</span>
      <ChevronRightIcon />
    </button>
  )
}

function SettingsOptionList<T extends string>({
  label,
  onBack,
  onSelect,
  options,
  value
}: {
  label: string
  onBack: () => void
  onSelect: (value: T) => void
  options: Array<{ value: T; label: string }>
  value: T
}) {
  return (
    <>
      <button className={`${SIDEBAR_MENU_ROW_CLASS} font-semibold`} onClick={onBack} type="button">
        <ChevronRightIcon className="rotate-180" />
        {label}
      </button>
      <div className={SIDEBAR_DIVIDER_CLASS} />
      {options.map((option) => (
        <button className={SIDEBAR_MENU_ROW_CLASS} key={option.value} onClick={() => onSelect(option.value)} type="button">
          <CheckIcon visible={option.value === value} />
          <span>{option.label}</span>
        </button>
      ))}
    </>
  )
}

function SettingsCheckboxList<T extends string>({
  label,
  onBack,
  onToggle,
  options,
  values
}: {
  label: string
  onBack: () => void
  onToggle: (value: T) => void
  options: Array<{ value: T; label: string }>
  values: T[]
}) {
  return (
    <>
      <button className={`${SIDEBAR_MENU_ROW_CLASS} font-semibold`} onClick={onBack} type="button">
        <ChevronRightIcon className="rotate-180" />
        {label}
      </button>
      <div className={SIDEBAR_DIVIDER_CLASS} />
      {options.map((option) => (
        <button
          aria-checked={values.includes(option.value)}
          className={SIDEBAR_MENU_ROW_CLASS}
          key={option.value}
          onClick={() => onToggle(option.value)}
          role="checkbox"
          type="button"
        >
          <CheckIcon visible={values.includes(option.value)} />
          <span>{option.label}</span>
        </button>
      ))}
    </>
  )
}

function optionLabel<T extends string>(options: Array<{ value: T; label: string }>, value: T, t: TFunction<"nav">) {
  const label = options.find((option) => option.value === value)?.label
  return label ? t(label) : value
}

function localizeOptions<T extends string>(options: Array<{ value: T; label: string }>, t: TFunction<"nav">) {
  return options.map((option) => ({ ...option, label: t(option.label) }))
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

function SettingsSlidersIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" fill="none" viewBox="0 0 24 24">
      <path d="M5 7h9m3 0h2M5 12h2m3 0h9M5 17h7m3 0h4" stroke="currentColor" strokeLinecap="round" strokeWidth="1.8" />
      <circle cx="16" cy="7" r="1.75" stroke="currentColor" strokeWidth="1.6" />
      <circle cx="9" cy="12" r="1.75" stroke="currentColor" strokeWidth="1.6" />
      <circle cx="14" cy="17" r="1.75" stroke="currentColor" strokeWidth="1.6" />
    </svg>
  )
}

function ChevronRightIcon({ className = "" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={`h-4 w-4 shrink-0 ${className}`} fill="none" viewBox="0 0 24 24">
      <path d="m9 6 6 6-6 6" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" />
    </svg>
  )
}

function CheckIcon({ visible }: { visible: boolean }) {
  return (
    <svg aria-hidden="true" className={`h-4 w-4 shrink-0 ${visible ? "text-brand" : "text-transparent"}`} fill="none" viewBox="0 0 24 24">
      <path d="m5 12 4 4 10-10" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="2" />
    </svg>
  )
}

function RecentChatActivityMarker({ active }: { active: boolean }) {
  if (active) {
    return (
      <span className={RECENT_CHAT_MARKER_CELL_CLASS} data-testid="agent-replying-marker">
        <span aria-hidden="true" className="inline-flex h-2 w-3.5 items-center justify-between">
          {[0, 1, 2].map((index) => (
            <span aria-hidden="true" className="h-1 w-1 animate-bounce rounded-full bg-brand" key={index} style={{ animationDelay: `${index * 140}ms` }} />
          ))}
        </span>
      </span>
    )
  }

  return null
}

function JobStateMarkers({ summary }: { summary?: ChatJobSummary }) {
  if (!summary) return null
  const activity = summary.jobs.filter((job) => job.group === "running").map(resolveJobStatus)
  const results = summary.jobs.filter((job) => job.group === summary.outcome).map(resolveJobStatus)
  const active = activity.find((status) => status.key === "running") ?? activity[0]
  const outcome = results.find((status) => status.tone === "danger") ?? results[0]
  return (
    <>
      {summary.active_count > 0 ? (
        <span className={RECENT_CHAT_MARKER_CELL_CLASS} data-testid="job-running-marker">
          <WorkStatusIcon status={active ?? resolveJobStatus({ state: "running" })} />
        </span>
      ) : null}
      {summary.outcome ? (
        <span className={RECENT_CHAT_MARKER_CELL_CLASS} data-testid={`job-${summary.outcome}-marker`}>
          <WorkStatusIcon status={outcome ?? resolveJobStatus({ state: summary.outcome })} />
        </span>
      ) : null}
      {summary.active_count > 1 ? (
        <span className="rounded-full bg-info-surface px-1.5 text-[10px] font-semibold leading-4 text-info-text" data-testid="job-running-count">
          {summary.active_count}
        </span>
      ) : null}
    </>
  )
}

function rollupJobSummaries(chats: ChatNavRecord[]): ChatJobSummary {
  const jobsById = new Map<number, ChatJobSummary["jobs"][number]>()
  const epics: ChatJobSummary["epics"] = {}
  chats
    .flatMap((chat) => {
      Object.assign(epics, chat.job_summary?.epics)
      return chat.job_summary?.jobs || []
    })
    .forEach((job) => {
      const existing = jobsById.get(job.id)
      if (!existing || (!existing.group && job.group)) jobsById.set(job.id, job)
    })
  const jobs = Array.from(jobsById.values())
  const active_count = jobs.filter((job) => job.group === "running").length
  const outcome = jobs.some((job) => job.group === "failed") ? "failed" : jobs.some((job) => job.group === "ready") ? "ready" : null
  return { active_count, outcome, jobs, epics }
}

function IndicatorPopover({
  canHover,
  chat,
  children,
  prefix,
  rowHovered
}: {
  canHover: boolean
  chat: ChatNavRecord
  children: ReactNode
  prefix: string
  rowHovered: boolean
}) {
  const { t } = useTranslation("nav")
  const [open, setOpen] = useState(false)
  const { floatingStyles, refs } = useFloating({
    middleware: [offset(6), flip({ fallbackPlacements: ["right", "left"] }), shift({ padding: 8 })],
    placement: "right-start",
    whileElementsMounted: autoUpdate
  })
  const referenceRef = useRef<HTMLSpanElement>(null)
  const floatingRef = useRef<HTMLDivElement>(null)
  const closeTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null)
  const touchClickStartedOpenRef = useRef<boolean | null>(null)
  const mergedReferenceRef = useMergeRefs([referenceRef, refs.setReference])
  const mergedFloatingRef = useMergeRefs([floatingRef, refs.setFloating])
  const cancelClose = () => {
    if (closeTimerRef.current !== null) clearTimeout(closeTimerRef.current)
    closeTimerRef.current = null
  }
  const scheduleClose = () => {
    cancelClose()
    closeTimerRef.current = setTimeout(() => setOpen(false), 100)
  }
  const focusRemainsInPopover = (nextTarget: EventTarget | null) => {
    const node = nextTarget instanceof Node ? nextTarget : null
    return Boolean(node && (referenceRef.current?.contains(node) || floatingRef.current?.contains(node)))
  }
  useEffect(() => () => cancelClose(), [])
  useEffect(() => {
    if (canHover && rowHovered) {
      cancelClose()
      setOpen(true)
    } else {
      scheduleClose()
    }
  }, [canHover, rowHovered])
  const replying = Boolean(chat.turn_in_flight || chat.agent_busy)
  const jobs = chat.job_summary?.jobs.filter((job) => job.group) || []
  const goal = chat.active_goal && ["active", "paused"].includes(chat.active_goal.status) ? chat.active_goal : null
  const hasIndicator =
    replying ||
    jobs.length > 0 ||
    Boolean(goal) ||
    (chat.pending_proposal_count ?? 0) > 0 ||
    Boolean(chat.coding_checkout_uncommitted) ||
    (chat.scratchpad_items_count ?? 0) > 0
  if (!hasIndicator) return <>{children}</>
  const groups = ["running", "failed", "ready"] as const
  const sections: ReactNode[] = []
  if (replying) sections.push(<div key="replying">{t("popover_agent_replying")}</div>)
  if (jobs.length)
    sections.push(
      <div className="space-y-2" key="jobs">
        <div className="font-semibold">{t("popover_jobs")}</div>
        {groups.map((group) => {
          const rows = jobs.filter((job) => job.group === group)
          if (!rows.length) return null
          return (
            <div key={group}>
              <div className="text-xs font-medium text-text-secondary">{t(`popover_job_${group}`)}</div>
              <JobActivityRows
                epics={chat.job_summary?.epics || {}}
                group={group}
                onNestedOpenChange={(nestedOpen) => (nestedOpen ? cancelClose() : scheduleClose())}
                prefix={prefix}
                rows={rows}
                t={t}
              />
            </div>
          )
        })}
      </div>
    )
  if (goal)
    sections.push(
      <div key="goal">
        <span className="font-semibold">{t("popover_goal")}</span>
        <div>{t(goal.status === "paused" ? "popover_goal_paused" : "popover_goal_active")}</div>
      </div>
    )
  const hasPendingActions = Boolean(chat.pending_proposal_count || chat.coding_checkout_uncommitted)
  if (hasPendingActions)
    sections.push(
      <div key="pending">
        <span className="font-semibold">{t("popover_pending_actions")}</span>
        <div>
          {t("popover_pending_count", { count: chat.pending_proposal_count })}
          {chat.coding_checkout_uncommitted ? ` · ${t("title_uncommitted")}` : ""}
        </div>
      </div>
    )
  if (chat.scratchpad_items_count)
    sections.push(
      <div key="scratch">
        <span className="font-semibold">{t("popover_scratchpad")}</span>
        <div>{t("popover_scratchpad_count", { count: chat.scratchpad_items_count })}</div>
      </div>
    )
  return (
    <>
      <span
        aria-expanded={open}
        // On touch the tap target is 44px, but through an overlay that takes no
        // layout space: a 44px slot made every sidebar row 44px tall.
        className={canHover ? undefined : "relative inline-flex h-full w-full items-center justify-center after:absolute after:-inset-2.5 after:content-['']"}
        role="button"
        onClick={(event) => {
          if (canHover) return
          event.preventDefault()
          event.stopPropagation()
          cancelClose()
          const startedOpen = touchClickStartedOpenRef.current
          touchClickStartedOpenRef.current = null
          setOpen((current) => (startedOpen === null ? !current : !startedOpen))
        }}
        onBlur={(event) => {
          if (!focusRemainsInPopover(event.relatedTarget)) scheduleClose()
        }}
        onFocus={() => {
          cancelClose()
          setOpen(true)
        }}
        onMouseEnter={() => {
          if (!canHover) return
          cancelClose()
          setOpen(true)
        }}
        onMouseLeave={() => {
          if (!canHover) return
          scheduleClose()
        }}
        onPointerDown={() => {
          if (!canHover) touchClickStartedOpenRef.current = open
        }}
        ref={mergedReferenceRef}
        tabIndex={0}
      >
        {children}
      </span>
      {open ? (
        <FloatingPortal>
          <div
            className="z-[100] max-h-[33dvh] w-64 overflow-y-auto overscroll-contain rounded-lg border border-border bg-surface-raised p-3 text-xs text-text-primary shadow-xl"
            data-testid="recent-chat-indicator-popover"
            onBlur={(event) => {
              if (!focusRemainsInPopover(event.relatedTarget)) scheduleClose()
            }}
            onFocus={cancelClose}
            onMouseEnter={cancelClose}
            onMouseLeave={scheduleClose}
            ref={mergedFloatingRef}
            style={floatingStyles}
          >
            {sections.map((section, index) => (
              <div className={index ? "mt-2 border-t border-border pt-2" : ""} key={index}>
                {section}
              </div>
            ))}
          </div>
        </FloatingPortal>
      ) : null}
    </>
  )
}

function JobActivityRows({
  epics,
  group,
  onNestedOpenChange,
  prefix,
  rows,
  t
}: {
  epics: ChatJobSummary["epics"]
  group: "running" | "failed" | "ready"
  onNestedOpenChange: (open: boolean) => void
  prefix: string
  rows: ChatJobSummary["jobs"]
  t: TFunction<"nav">
}) {
  const [expanded, setExpanded] = useState<Record<string, boolean>>({})
  const { t: common } = useTranslation("common")
  const epicRows = new Map<number, { epic: ChatJobSummary["epics"][string]; jobs: ChatJobSummary["jobs"] }>()
  const standalone: ChatJobSummary["jobs"] = []

  rows.forEach((job) => {
    const epic = job.epic_id == null ? undefined : epics[String(job.epic_id)]
    if (!epic) {
      standalone.push(job)
      return
    }
    const entry = epicRows.get(epic.id)
    if (entry) entry.jobs.push(job)
    else epicRows.set(epic.id, { epic, jobs: [job] })
  })

  return (
    <div className="mt-1 space-y-1.5" data-testid={`job-group-${group}`}>
      {Array.from(epicRows.values()).map(({ epic, jobs }) => {
        const key = `${group}-${epic.id}`
        const isExpanded = expanded[key] ?? epic.needs_attention
        const progressed = ["merged", "approved", "implemented", "landing", "no_change_needed", "completed"].reduce(
          (sum, state) => sum + (epic.state_counts[state] ?? 0),
          0
        )
        const stepCounts = jobs.reduce<Record<string, number>>((counts, job) => {
          const label = job.step || common(resolveJobStatus(job).labelKey)
          counts[label] = (counts[label] ?? 0) + 1
          return counts
        }, {})
        const stepSummary = Object.entries(stepCounts)
          .map(([step, count]) => `${count} ${step.replace(/_/g, " ")}`)
          .join(" · ")

        return (
          <div className="overflow-visible rounded-lg border border-border bg-surface" data-testid={`epic-job-group-${epic.id}`} key={key}>
            <div className="p-2">
              <div className="flex min-w-0 items-center gap-1.5">
                <SlugHoverCard href={withRoutePrefix(`/epics/${epic.slug}`, prefix)} id={epic.id} kind="epic" onOpenChange={onNestedOpenChange}>
                  <Link className="shrink-0 font-mono font-semibold text-brand hover:underline" to={withRoutePrefix(`/epics/${epic.slug}`, prefix)}>
                    {epic.slug}
                  </Link>
                </SlugHoverCard>
                {epic.title ? <span className="min-w-0 flex-1 truncate text-text-secondary">{epic.title}</span> : <span className="flex-1" />}
                <span className="shrink-0 text-[11px] font-medium text-text-secondary">{t("popover_epic_progress", { progressed, total: epic.total })}</span>
                <button
                  aria-expanded={isExpanded}
                  aria-label={t(isExpanded ? "popover_epic_collapse" : "popover_epic_expand", { slug: epic.slug })}
                  className="rounded p-0.5 text-text-secondary hover:bg-surface-subtle focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand"
                  onClick={() => setExpanded((current) => ({ ...current, [key]: !isExpanded }))}
                  type="button"
                >
                  <ChevronDownIcon className={`h-3.5 w-3.5 transition-transform ${isExpanded ? "" : "-rotate-90"}`} />
                </button>
              </div>
              <WorkStatusProgress counts={epic.state_counts} total={epic.total} />
              <div className="mt-1 text-[11px] text-text-secondary">{stepSummary}</div>
            </div>
            {isExpanded ? (
              <div className="border-t border-border px-2 py-1">
                {jobs.map((job) => (
                  <JobActivityRow job={job} key={job.id} onNestedOpenChange={onNestedOpenChange} prefix={prefix} t={t} />
                ))}
              </div>
            ) : null}
          </div>
        )
      })}
      {standalone.map((job) => (
        <JobActivityRow job={job} key={job.id} onNestedOpenChange={onNestedOpenChange} prefix={prefix} t={t} />
      ))}
    </div>
  )
}

function JobActivityRow({
  job,
  onNestedOpenChange,
  prefix,
  t
}: {
  job: ChatJobSummary["jobs"][number]
  onNestedOpenChange: (open: boolean) => void
  prefix: string
  t: TFunction<"nav">
}) {
  const { t: common } = useTranslation("common")
  const status = resolveJobStatus(job)
  const label = common(status.labelKey)
  const timestamp = job.started_at || job.finished_at
  return (
    <div className="flex min-w-0 items-center gap-1 py-0.5">
      <SlugHoverCard href={withRoutePrefix(job.app_path, prefix)} id={job.id} kind="job" onOpenChange={onNestedOpenChange}>
        <Link className="shrink-0 font-medium text-brand hover:underline" to={withRoutePrefix(job.app_path, prefix)}>
          {job.slug}
        </Link>
      </SlugHoverCard>
      <span className="shrink-0" role="img" aria-label={label} title={label}>
        <WorkStatusIcon status={status} />
      </span>
      <span className="truncate text-text-secondary">{job.step?.replaceAll("_", " ") || label}</span>
      {timestamp ? <span className="ml-auto shrink-0 text-text-secondary">· {elapsedLabel(timestamp, t)}</span> : null}
    </div>
  )
}

function elapsedLabel(startedAt: string, t: TFunction<"nav">) {
  const minutes = Math.max(0, Math.floor((Date.now() - new Date(startedAt).getTime()) / 60_000))
  return t("popover_elapsed", { count: minutes })
}

function ChatModeIcon({ codingModeEnabled, localModeEnabled, mode }: { codingModeEnabled: boolean; localModeEnabled: boolean; mode?: ChatMode | null }) {
  if (codingModeEnabled && mode === "coding") {
    return (
      <svg
        aria-hidden="true"
        className="mt-0.5 h-3.5 w-3.5 shrink-0 text-indigo-400 dark:text-indigo-400"
        data-testid="mode-icon-coding"
        fill="none"
        viewBox="0 0 24 24"
      >
        <polyline points="4 17 10 11 4 5" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" />
        <line stroke="currentColor" strokeLinecap="round" strokeWidth="1.8" x1="12" x2="20" y1="19" y2="19" />
      </svg>
    )
  }
  if (localModeEnabled && mode === "local") {
    return (
      <svg
        aria-hidden="true"
        className="mt-0.5 h-3.5 w-3.5 shrink-0 text-emerald-500 dark:text-emerald-400"
        data-testid="mode-icon-local"
        fill="none"
        viewBox="0 0 24 24"
      >
        <path d="M4 17.5V6a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v11.5" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" />
        <path d="M2 19h20" stroke="currentColor" strokeLinecap="round" strokeWidth="1.8" />
      </svg>
    )
  }
  return (
    <svg
      aria-hidden="true"
      className="mt-0.5 h-3.5 w-3.5 shrink-0 text-gray-300 dark:text-gray-600"
      data-testid="mode-icon-planning"
      fill="none"
      viewBox="0 0 24 24"
    >
      <path
        d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8l-6-6z"
        stroke="currentColor"
        strokeLinecap="round"
        strokeLinejoin="round"
        strokeWidth="1.8"
      />
      <path d="M14 2v6h6M16 13H8M16 17H8" stroke="currentColor" strokeLinecap="round" strokeWidth="1.8" />
    </svg>
  )
}

function canArchiveChat(chat: ChatNavRecord) {
  return chat.user_id === chat.current_user_id && chat.independently_archivable !== false && chat.agent_appearance?.coworker_chat_role !== "main"
}

function RecentChatActionsMenu({
  chat,
  coworkerMain = false,
  deleteDisabled = false,
  onDelete,
  onNotice,
  onTogglePin,
  open,
  search,
  setOpen
}: {
  chat: ChatNavRecord
  coworkerMain?: boolean
  deleteDisabled?: boolean
  onDelete: () => void
  onNotice: (message: string | null) => void
  onTogglePin: () => void
  open: boolean
  search: string
  setOpen: (open: boolean | ((value: boolean) => boolean)) => void
}) {
  const location = useLocation()
  const queryClient = useQueryClient()
  const { t } = useTranslation("chat")
  const [renameOpen, setRenameOpen] = useState(false)
  const [deleteConfirmOpen, setDeleteConfirmOpen] = useState(false)
  // Dropdown opens upward by default (placement "top-end", matching the old
  // fixed `bottom-full right-0`), but flip/shift reposition it within the
  // viewport when a chat near the top of the sidebar leaves no room above
  // the trigger — otherwise rows at the top of a tall menu render off-screen
  // with no way to scroll back up to them.
  const { floatingStyles, refs: floatingRefs } = useFloating({
    middleware: [offset(4), flip(), shift({ padding: 8 })],
    placement: "top-end"
  })
  const menuRef = useDismissiblePopup<HTMLDivElement>(open, () => setOpen(false), [floatingRefs.floating])
  const referenceRef = useMergeRefs([menuRef, floatingRefs.setReference])
  const prefix = location.pathname.startsWith("/app-shell") ? "/app-shell" : ""
  const active = chat.id === activeChatIdFromPath(location.pathname)
  const chatBookmarks = useChatBookmarks(chat.id, search, open)
  const bookmarks = chatBookmarks.data?.bookmarks ?? []
  const loadingBookmarks = open && chatBookmarks.isPending
  const currentUserIsOwner = chat.user_id === chat.current_user_id

  const markRead = useMutation({
    mutationFn: () => markChatRead(chat.id),
    onSuccess: (payload) => {
      updateRecentChatCache(queryClient, payload.chat)
      updateChatUnread(queryClient, chat.id, false)
      setOpen(false)
    }
  })

  const markUnread = useMutation({
    mutationFn: () => markChatUnread(chat.id),
    onSuccess: (payload) => {
      updateRecentChatCache(queryClient, payload.chat)
      updateChatUnread(queryClient, chat.id, true)
      setOpen(false)
    }
  })

  const rename = useMutation({
    mutationFn: (title: string) => renameChat(`/api/v1/app/chats/${chat.id}/rename`, title),
    onSuccess: (payload) => {
      updateRecentChatCache(queryClient, payload.chat)
      queryClient.setQueriesData({ queryKey: ["chats", String(chat.id)] }, (current: unknown) =>
        current && typeof current === "object" ? { ...current, chat: { ...(current as { chat?: object }).chat, ...payload.chat } } : current
      )
      setRenameOpen(false)
      onNotice(null)
    },
    onError: (error) => {
      onNotice(error instanceof ApiError && error.message ? error.message : t("chat:unable_to_rename"))
    }
  })

  const discardCodingChanges = useMutation({
    mutationFn: () => cancelCodingCheckout(`/api/v1/app/chats/${chat.id}/coding_checkout`),
    onSuccess: (payload) => {
      updateRecentChatCache(queryClient, payload.chat)
      queryClient.setQueriesData({ queryKey: ["chats", String(chat.id)] }, payload)
      setOpen(false)
      onNotice(t("chat:coding_checkout_cancelled_notice"))
    },
    onError: (error) => {
      onNotice(error instanceof ApiError && error.message ? error.message : t("chat:coding_checkout_cancel_error"))
    }
  })

  function submitRename(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (rename.isPending) return

    const form = event.currentTarget
    const title = new FormData(form).get("chat_title")?.toString().trim() || ""
    if (title.length === 0) return

    rename.mutate(title)
  }

  return (
    <div className={`absolute ${coworkerMain ? "right-10" : "right-2"} top-1/2 z-10 -translate-y-1/2`} data-testid="recent-chat-action-slot" ref={referenceRef}>
      <button
        aria-expanded={open}
        aria-label={t("chat:chat_actions_for", { title: sidebarChatTitle(chat, t("chat:new_title")) })}
        className={`inline-flex h-6 w-6 items-center justify-center rounded text-gray-500 hover:bg-brand/10 hover:text-brand focus:opacity-100 dark:text-gray-400 ${open ? "opacity-100" : "opacity-0 group-hover/recent-chat:opacity-100"}`}
        onClick={() => setOpen((value) => !value)}
        type="button"
      >
        ...
      </button>
      {open ? (
        <FloatingPortal>
          <div className={surfaceClasses("raised", "none", "z-50 w-48 py-1 text-xs")} ref={floatingRefs.setFloating} style={floatingStyles}>
            {loadingBookmarks ? (
              <div className="px-3 py-2 text-gray-400 dark:text-gray-500">{t("chat:loading_bookmarks")}</div>
            ) : bookmarks.length > 0 ? (
              <>
                <div className="px-3 py-2 font-semibold text-gray-700 dark:text-gray-200">{t("chat:bookmarks")}</div>
                <div className="max-h-48 overflow-y-auto">
                  {bookmarks.map((bookmark) => {
                    const anchorMessageId = bookmark.anchor_message_id ?? bookmark.chat_message_id

                    return (
                      <a
                        className="block truncate px-3 py-2 text-gray-700 hover:bg-brand/10 hover:text-brand dark:text-gray-300"
                        href={active ? `#message-${anchorMessageId}` : withRoutePrefix(`${chat.chat_path}#message-${anchorMessageId}`, prefix)}
                        key={bookmark.id}
                        onClick={() => setOpen(false)}
                      >
                        {bookmark.label}
                      </a>
                    )
                  })}
                </div>
              </>
            ) : (
              <div className="px-3 py-2 text-gray-400 dark:text-gray-500">{t("chat:no_bookmarks")}</div>
            )}
            <div className={SIDEBAR_DIVIDER_CLASS} />
            {currentUserIsOwner ? (
              <button
                className={SIDEBAR_ACTION_BUTTON_CLASS}
                onClick={() => {
                  onTogglePin()
                  setOpen(false)
                }}
                type="button"
              >
                <PinIcon className="h-4 w-4 shrink-0" />
                {chat.pinned ? t("chat:unpin") : t("chat:pin")}
              </button>
            ) : null}
            <button
              className={SIDEBAR_ACTION_BUTTON_CLASS}
              disabled={markRead.isPending || markUnread.isPending}
              onClick={() => (chat.unread ? markRead.mutate() : markUnread.mutate())}
              type="button"
            >
              {chat.unread ? t("chat:mark_as_read") : t("chat:mark_as_unread")}
            </button>
            <button
              className={SIDEBAR_ACTION_BUTTON_CLASS}
              onClick={() => {
                setOpen(false)
                setRenameOpen(true)
              }}
              type="button"
            >
              {t("chat:rename")}
            </button>
            {chat.coding_checkout_uncommitted ? (
              <button
                className={`${SIDEBAR_ACTION_BUTTON_CLASS} text-warning-text hover:bg-warning-surface disabled:cursor-not-allowed disabled:opacity-60`}
                disabled={discardCodingChanges.isPending}
                onClick={() => discardCodingChanges.mutate()}
                type="button"
              >
                {t("chat:discard_coding_changes")}
              </button>
            ) : null}
            <div className={SIDEBAR_DIVIDER_CLASS} />
            <div className="px-3 py-1.5">
              <CopyableSlug slug={`CHAT-${chat.id}`} />
            </div>
            <div className={SIDEBAR_DIVIDER_CLASS} />
            {canArchiveChat(chat) ? (
              <button
                className={SIDEBAR_DANGER_BUTTON_CLASS}
                disabled={deleteDisabled}
                onClick={() => {
                  setOpen(false)
                  setDeleteConfirmOpen(true)
                }}
                type="button"
              >
                <HideIcon />
                <span>{t("chat:archive")}</span>
              </button>
            ) : null}
          </div>
        </FloatingPortal>
      ) : null}
      {/* Both confirm dialogs render through a portal: this menu wrapper is
          `absolute … -translate-y-1/2`, and a CSS transform makes an ancestor
          the containing block for fixed-position descendants — an inline
          `fixed inset-0` overlay here would be sized/clipped to the chat row
          instead of the viewport. */}
      {renameOpen
        ? createPortal(
            <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/30 p-4" role="presentation">
              <form aria-modal="true" className={surfaceClasses("panel", "md", "w-full max-w-sm shadow-xl")} onSubmit={submitRename} role="dialog">
                <div className="flex items-start justify-between gap-3">
                  <h2 className="text-base font-semibold text-text-primary">{t("chat:rename_chat_title")}</h2>
                  <button
                    aria-label={t("chat:cancel")}
                    className={SIDEBAR_DIALOG_CLOSE_CLASS}
                    disabled={rename.isPending}
                    onClick={() => setRenameOpen(false)}
                    type="button"
                  >
                    <CloseIcon className="h-4 w-4" />
                  </button>
                </div>
                <label className="mt-4 block text-sm font-medium text-text-primary" htmlFor={`rename-chat-${chat.id}`}>
                  {t("chat:rename_chat_label")}
                </label>
                <Input
                  autoFocus
                  className="mt-1"
                  defaultValue={chat.title || ""}
                  disabled={rename.isPending}
                  id={`rename-chat-${chat.id}`}
                  maxLength={120}
                  name="chat_title"
                  required
                  type="text"
                />
                <div className="mt-4 flex justify-end gap-2">
                  <Button disabled={rename.isPending} onClick={() => setRenameOpen(false)} variant="secondary">
                    {t("chat:cancel")}
                  </Button>
                  <Button disabled={rename.isPending} type="submit" variant="primary">
                    {t("chat:save")}
                  </Button>
                </div>
              </form>
            </div>,
            document.body
          )
        : null}
      {deleteConfirmOpen
        ? createPortal(
            <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/30 p-4" role="presentation">
              <Surface aria-modal="true" className="w-full max-w-sm shadow-xl" role="dialog">
                <div className="flex items-start justify-between gap-3">
                  <h2 className="text-base font-semibold text-text-primary">{t("chat:archive_chat_title")}</h2>
                  <button aria-label={t("chat:cancel")} className={SIDEBAR_DIALOG_CLOSE_CLASS} onClick={() => setDeleteConfirmOpen(false)} type="button">
                    <CloseIcon className="h-4 w-4" />
                  </button>
                </div>
                <p className="mt-3 text-sm text-text-secondary">{t("chat:archive_confirm_body")}</p>
                <div className="mt-4 flex justify-end gap-2">
                  <Button onClick={() => setDeleteConfirmOpen(false)} variant="secondary">
                    {t("chat:cancel")}
                  </Button>
                  <Button
                    disabled={deleteDisabled}
                    onClick={() => {
                      setDeleteConfirmOpen(false)
                      onDelete()
                    }}
                    variant="danger"
                  >
                    {t("chat:archive_confirm")}
                  </Button>
                </div>
              </Surface>
            </div>,
            document.body
          )
        : null}
    </div>
  )
}
