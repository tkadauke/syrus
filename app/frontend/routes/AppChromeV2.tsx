import { WorkspaceOwner } from "../actions/workspace/WorkspaceOwner"
import { CarouselControls } from "../components/CarouselControls"
import { PUBLILIUS_SYRUS_QUOTES } from "./appChromeV2/quotes"
import {
  ChevronDownIcon,
  GripIcon,
  MenuIcon,
  MoonIcon,
  PlusIcon,
  SearchIcon,
  SetupIcon,
  SunIcon,
  SystemThemeIcon,
  TeamIcon,
  UserIcon
} from "./appChromeV2/icons"
import { markPublicLocaleReconciled } from "../i18n/publicLocale"
import {
  SIDEBAR_COLLAPSED_KEY,
  SIDEBAR_COLLAPSED_WIDTH,
  SIDEBAR_DEFAULT_WIDTH,
  SIDEBAR_MAX_WIDTH,
  SIDEBAR_SNAP_WIDTH,
  SIDEBAR_WIDTH_KEY,
  activeChatIdFromPath,
  adminNavItemActive,
  adminNavLinkClass,
  bugReportContext,
  clampSidebarWidth,
  isAdminPath,
  isAuthPath,
  normalizedAppPath,
  popupButtonClass,
  popupLinkClass,
  redirectsToSetup,
  sidebarLinkClass,
  storedSidebarCollapsed,
  storedSidebarWidth,
  withRoutePrefix
} from "./appChromeV2/helpers"
import { buildAdminNavItems, filterAdminNavItems, type AdminNavGroup, type MergedAdminNavItem } from "./appChromeV2/adminNav"
import { applySidebarNavHidden, applySidebarNavOrder, buildSidebarNavItems, sidebarNavItemActive } from "./appChromeV2/sidebarNav"
import { RecentChatsSidebar } from "./appChromeV2/RecentChatsSidebar"
import { ShortcutPreference, useShortcutPreference } from "../components/goto/shortcutPreference"
import { GoToLauncher } from "../components/goto/GoToLauncher"
import { GoToTrigger } from "../components/goto/GoToTrigger"
import { ActivityProvider } from "../components/activity/ActivityProvider"
import { PermissionInboxDrawer } from "../components/PermissionInboxDrawer"
import { QuestionInboxDrawer, useOpenAgentQuestions } from "../components/QuestionInboxDrawer"
import { usePendingApprovals } from "../components/activity/usePendingApprovals"
import { ToolPresentationModal } from "./chat/ToolPresentationModal"
import { useMediaQuery } from "./dashboard/components"
import { useMutation, useQueries, useQuery, useQueryClient } from "@tanstack/react-query"
import {
  type CSSProperties,
  type DragEvent,
  type FormEvent,
  type MouseEvent,
  type MutableRefObject,
  type ReactElement,
  type ReactNode,
  type UIEvent as ReactUIEvent,
  type WheelEvent as ReactWheelEvent,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState
} from "react"
import { useTranslation } from "react-i18next"
import { Link, Navigate, Outlet, useLocation, useNavigate } from "react-router-dom"
import { fetchBootstrap, type BootstrapPayload, type SystemAlertAction } from "../api/bootstrap"
import { createEmptyChat, createGroupChat, fetchNewChat, NEW_CHAT_PICKER_STALE_TIME } from "../api/chats"
import { getJson, postJson } from "../api/client"
import { signOut } from "../api/auth"
import {
  dashboardApiSearch,
  dashboardChromeSearch,
  dashboardSubjectFromPath,
  fetchDashboardChrome,
  fetchDashboardControls,
  mergeDashboardPayload,
  type DashboardChromePayload,
  type DashboardRowsPayload,
  type DashboardSubject
} from "../api/dashboard"
import { fetchAdminPluginPages } from "../api/adminPluginPages"
import { fetchAdminMaintenanceTask, fetchMaintenanceSidebar, runMaintenanceTaskAction, type MaintenanceTask } from "../api/maintenanceTasks"
import { updateSidebarNavOrder } from "../api/sidebarNavOrder"
import { fetchSidebarPluginPages, type SidebarPluginPage } from "../api/sidebarPages"
import { fetchSmartFolderNavigation, sidebarFolderQueryKey } from "../api/smartFolders"
import { fetchTheme, fetchThemePickerThemes } from "../api/themes"
import { useT } from "../hooks/useT"
import { BugIcon, BugReportButton, type BugReportButtonHandle } from "../components/BugReportButton"
import { Input } from "../components/Input"
import { BugReportContext } from "../lib/bugReportContext"
import type { BugReportOpenOptions, BugReportOptionalAttachment } from "../lib/bugReportOptionalAttachments"
import { BuildBadge } from "../components/BuildBadge"
import { AttentionBadge } from "../components/AttentionBadge"
import { Button } from "../components/Button"
import { CloseIcon } from "../components/CloseIcon"
import { AgentProviderConnectPanel, agentProviderHasConnectPanel, type ConnectableAgentProvider } from "../components/AgentProviderConnectPanel"
import { AdminSmartFolderNav } from "../components/AdminSmartFolderNav"
import { DashboardSmartFolderNav } from "../components/DashboardSmartFolderNav"
import { Modal } from "../components/Modal"
import { NoticeToast } from "../components/NoticeToast"
import { MutationError } from "../components/MutationError"
import { ConnectionStatusButton } from "../components/ConnectionStatus"
import { NotificationsBell } from "../components/Notifications"
import { useConnectionContext } from "../lib/connectionContext"
import { ShellNotices } from "../components/ShellNotices"
import { SyrusBrand } from "../components/SyrusBrand"
import { ThemeProvider, useTheme, type Theme } from "../contexts/ThemeContext"
import { InactiveShortcutsProvider, ShortcutsProvider, useShortcut } from "../contexts/ShortcutsContext"
import { ShortcutsHelpModal } from "../components/ShortcutsHelpModal"
import { TaskActions, TaskDocumentationModal, TaskProgress } from "./AdminMaintenanceTasks"
import { LinkText, Surface } from "../components/ui"
import { useDismissiblePopup } from "../lib/useDismissiblePopup"
import { updateRecentChatCache } from "../lib/chatCache"
import { ParticipantPickerModal } from "./chat/ParticipantPicker"
import { firstUnstartedChatInRecentCaches } from "../lib/unstartedChat"
import { useResizableSplitter } from "./chat/useResizableSplitter"
import { MOBILE_CHROME_BOTTOM_OVERLAP_CLASS, MOBILE_CHROME_SURFACE_CLASS, MobileChromeContext } from "../components/mobileChrome"
import { CHAT_MOBILE_HEADER_SCROLL_DELTA_THRESHOLD_PX } from "./chat/constants"
import { keyboardVisualViewport } from "../lib/visualViewport"
import { ApiVersionBanner } from "../components/ApiVersionBanner"

export const PUBLILIUS_SYRUS_WIKIPEDIA_URL = "https://en.wikipedia.org/wiki/Publilius_Syrus"
export const OPEN_CHAT_DRAWER_EVENT = "syrus:open-chat-drawer"
const SYSTEM_ALERT_REFRESH_INTERVAL_MS = 30_000
const SYSTEM_ALERT_DISMISSALS_KEY = "syrus.system_alert_dismissals"
const MAINTENANCE_SIDEBAR_STATE_KEY = "syrus.maintenance_sidebar.state"
const EMPTY_SIDEBAR_NAV_ORDER: string[] = []
const SETTINGS_POPUP_MENU_CLASS =
  "absolute bottom-full left-0 z-30 mb-2 w-60 rounded border border-gray-200 bg-white py-1 text-sm shadow-lg dark:border-gray-700 dark:bg-gray-950"
const HIDDEN_MOBILE_CHAT_HEADER_BUTTON_LAYOUT_CLASS =
  "fixed left-[max(0.75rem,env(safe-area-inset-left))] top-[max(0.75rem,env(safe-area-inset-top))] z-30 inline-flex h-11 w-11 items-center justify-center rounded-full"
const HIDDEN_MOBILE_CHAT_HEADER_BUTTON_TONE_CLASS =
  "border border-white/80 bg-gray-950 text-white shadow-lg ring-1 ring-gray-950/20 hover:bg-gray-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-brand dark:border-gray-700 dark:bg-white dark:text-gray-950 dark:hover:bg-gray-100"
const SIDEBAR_SEGMENTED_NAV_CLASS =
  "inline-flex max-w-full flex-wrap overflow-hidden rounded border border-gray-300 bg-white text-xs dark:border-gray-700 dark:bg-gray-900"
const SETTINGS_TRIGGER_BASE_CLASS =
  "flex min-w-0 items-center gap-2 rounded py-2 text-left text-sm text-gray-700 hover:bg-gray-100 hover:text-brand dark:text-gray-200 dark:hover:bg-gray-800"
const COLOR_THEME_TRIGGER_CLASS = "flex w-full items-center gap-2 rounded px-1 py-1 text-left hover:bg-surface-raised"
const MAINTENANCE_COLLAPSED_TRIGGER_CLASS =
  "flex w-full items-center justify-between gap-2 rounded border border-border bg-surface px-2 py-1.5 text-left text-xs text-text-secondary shadow-sm hover:bg-surface-raised"
const MOBILE_CHAT_APP_HEADER_FALLBACK_HEIGHT = 72
type MaintenanceSidebarState = { collapsed: boolean; hasTaskSnapshot: boolean; taskKeys: string[] }
type RootVisualViewportMetrics = {
  height: number
  offsetLeft: number
  offsetTop: number
  width: number
}

type SidebarHeaderMode = "wide" | "compact-brand" | "overflow"
const SIDEBAR_HEADER_WIDE_MIN_WIDTH = 344
// A 24px mark, a 12px gap and six controls at least 30px wide.
const SIDEBAR_HEADER_ACTIONS_MIN_WIDTH = 216

function randomPubliliusSyrusQuote() {
  return PUBLILIUS_SYRUS_QUOTES[Math.floor(Math.random() * PUBLILIUS_SYRUS_QUOTES.length)]
}

function maintenanceSidebarTaskKey(task: MaintenanceTask) {
  return `${task.id}:${task.task_key}`
}

function roundedViewportValue(value: number | undefined) {
  return Number.isFinite(value) ? Math.max(0, Math.round(value || 0)) : 0
}

function readRootVisualViewportMetrics(): RootVisualViewportMetrics | null {
  const viewport = keyboardVisualViewport()
  if (!viewport) return null
  const height = roundedViewportValue(viewport.height)
  const width = roundedViewportValue(viewport.width)
  if (height <= 0 || width <= 0) return null

  return {
    height,
    offsetLeft: roundedViewportValue(viewport.offsetLeft),
    offsetTop: roundedViewportValue(viewport.offsetTop),
    width
  }
}

function useRootVisualViewportStyle() {
  const [metrics, setMetrics] = useState(readRootVisualViewportMetrics)

  useLayoutEffect(() => {
    if (typeof window === "undefined" || !window.visualViewport) return

    const viewport = window.visualViewport
    let frame: number | null = null
    let settleTimer: number | null = null

    const updateMetrics = () => setMetrics(readRootVisualViewportMetrics())
    const scheduleUpdate = () => {
      updateMetrics()
      if (frame != null) {
        if (typeof window.cancelAnimationFrame === "function") {
          window.cancelAnimationFrame(frame)
        } else {
          window.clearTimeout(frame)
        }
      }
      if (settleTimer != null) window.clearTimeout(settleTimer)

      if (typeof window.requestAnimationFrame === "function") {
        frame = window.requestAnimationFrame(() => {
          frame = null
          updateMetrics()
        })
      } else {
        frame = window.setTimeout(() => {
          frame = null
          updateMetrics()
        }, 0)
      }
      settleTimer = window.setTimeout(() => {
        settleTimer = null
        updateMetrics()
      }, 250)
    }

    scheduleUpdate()
    viewport.addEventListener("resize", scheduleUpdate)
    viewport.addEventListener("scroll", scheduleUpdate)
    window.addEventListener("orientationchange", scheduleUpdate)
    window.addEventListener("pageshow", scheduleUpdate)
    window.addEventListener("resize", scheduleUpdate)

    return () => {
      viewport.removeEventListener("resize", scheduleUpdate)
      viewport.removeEventListener("scroll", scheduleUpdate)
      window.removeEventListener("orientationchange", scheduleUpdate)
      window.removeEventListener("pageshow", scheduleUpdate)
      window.removeEventListener("resize", scheduleUpdate)
      if (frame != null) {
        if (typeof window.cancelAnimationFrame === "function") {
          window.cancelAnimationFrame(frame)
        } else {
          window.clearTimeout(frame)
        }
      }
      if (settleTimer != null) window.clearTimeout(settleTimer)
    }
  }, [])

  useLayoutEffect(() => {
    const root = typeof document === "undefined" ? null : document.documentElement
    if (!root || !metrics) return

    root.style.setProperty("--syrus-app-viewport-height", `${metrics.height}px`)
    root.style.setProperty("--syrus-app-viewport-width", `${metrics.width}px`)
    root.style.setProperty("--syrus-app-viewport-offset-left", `${metrics.offsetLeft}px`)
    root.style.setProperty("--syrus-app-viewport-offset-top", `${metrics.offsetTop}px`)

    return () => {
      root.style.removeProperty("--syrus-app-viewport-height")
      root.style.removeProperty("--syrus-app-viewport-width")
      root.style.removeProperty("--syrus-app-viewport-offset-left")
      root.style.removeProperty("--syrus-app-viewport-offset-top")
    }
  }, [metrics])

  if (!metrics) return undefined

  return {
    "--syrus-app-viewport-height": `${metrics.height}px`,
    "--syrus-app-viewport-width": `${metrics.width}px`,
    "--syrus-app-viewport-offset-left": `${metrics.offsetLeft}px`,
    "--syrus-app-viewport-offset-top": `${metrics.offsetTop}px`,
    left: "var(--syrus-app-viewport-offset-left,0px)",
    position: "fixed",
    top: "var(--syrus-app-viewport-offset-top,0px)",
    width: "var(--syrus-app-viewport-width,100vw)"
  } as CSSProperties
}

function readMaintenanceSidebarState(): MaintenanceSidebarState {
  try {
    const raw = window.localStorage.getItem(MAINTENANCE_SIDEBAR_STATE_KEY)
    if (!raw) return { collapsed: false, hasTaskSnapshot: false, taskKeys: [] }

    const parsed = JSON.parse(raw)
    if (!parsed || typeof parsed !== "object" || !Array.isArray(parsed.taskKeys)) return { collapsed: false, hasTaskSnapshot: false, taskKeys: [] }

    return {
      collapsed: parsed.collapsed === true,
      hasTaskSnapshot: true,
      taskKeys: parsed.taskKeys.filter((key: unknown): key is string => typeof key === "string")
    }
  } catch {
    return { collapsed: false, hasTaskSnapshot: false, taskKeys: [] }
  }
}

function writeMaintenanceSidebarState({ collapsed, taskKeys }: { collapsed: boolean; taskKeys: string[] }) {
  try {
    window.localStorage.setItem(MAINTENANCE_SIDEBAR_STATE_KEY, JSON.stringify({ collapsed, taskKeys }))
  } catch {
    // Browser storage is a convenience here; the sidebar should still work without it.
  }
}

export function AppChromeV2({ children, initialBootstrap }: { children?: ReactNode; initialBootstrap: BootstrapPayload | null }) {
  const location = useLocation()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const { t } = useTranslation(["nav", "chat"])
  const prefix = location.pathname.startsWith("/app-shell") ? "/app-shell" : ""
  const normalizedPath = normalizedAppPath(location.pathname)
  const shouldLoadChromeBootstrap = !isAuthPath(normalizedPath)
  const bootstrap = useQuery({
    queryKey: ["bootstrap"],
    queryFn: fetchBootstrap,
    enabled: shouldLoadChromeBootstrap,
    initialData: initialBootstrap ?? undefined,
    staleTime: initialBootstrap ? Number.POSITIVE_INFINITY : 0,
    // Poll only while a system alert is showing so a recovered condition
    // (e.g. plugin fleet convergence) clears the banner without a reload.
    refetchInterval: (query) => (query.state.data?.system_alerts?.length ? SYSTEM_ALERT_REFRESH_INTERVAL_MS : false)
  })
  const data = bootstrap.data ?? initialBootstrap
  const user = data?.current_user
  useEffect(() => {
    if (!user) return

    void queryClient.prefetchQuery({
      queryKey: ["chats", "new"],
      queryFn: fetchNewChat,
      staleTime: NEW_CHAT_PICKER_STALE_TIME
    })
  }, [queryClient, user])
  const showAdminSubnav = Boolean(user?.admin && isAdminPath(normalizedPath))
  const quote = useMemo(randomPubliliusSyrusQuote, [])
  const showQuote = !normalizedPath.startsWith("/chats") && !normalizedPath.startsWith("/terminal") && !normalizedPath.startsWith("/db_browser")
  const inOnboarding = Boolean(data?.setup && !data.setup.complete)
  const onboardingChatStarted = Boolean(data?.setup?.chat_started)
  const tabsHidden = inOnboarding && !onboardingChatStarted
  const isDesktopSidebarViewport = useMediaQuery("(min-width: 1024px)", true)
  const reducedMotion = useMediaQuery("(prefers-reduced-motion: reduce)", false)
  const activeChatId = activeChatIdFromPath(location.pathname)
  const isMobileChatPage = activeChatId != null && !isDesktopSidebarViewport
  const isJobReviewPage = /^\/jobs\/[^/]+$/.test(normalizedPath) && new URLSearchParams(location.search).get("tab") === "review"
  const isMobileLayeredChromePage = isMobileChatPage || (isJobReviewPage && !isDesktopSidebarViewport)
  const [drawerOpen, setDrawerOpen] = useState(false)

  useEffect(() => {
    const openChatDrawer = () => setDrawerOpen(true)
    window.addEventListener(OPEN_CHAT_DRAWER_EVENT, openChatDrawer)
    return () => window.removeEventListener(OPEN_CHAT_DRAWER_EVENT, openChatDrawer)
  }, [])
  const [mobileChatHeaderOffset, setMobileChatHeaderOffset] = useState(0)
  const [mobileChatAppHeaderHeight, setMobileChatAppHeaderHeight] = useState(MOBILE_CHAT_APP_HEADER_FALLBACK_HEIGHT)
  const [mobileChatContentHeaderHeight, setMobileChatContentHeaderHeight] = useState(0)
  const mobileAppHeaderRef = useRef<HTMLDivElement | null>(null)
  const mobileLayeredChromeScrollTopRef = useRef(0)
  const mobileLayeredChromeUserScrollAtRef = useRef(0)
  const sidebarSplitter = useResizableSplitter({
    widthKey: SIDEBAR_WIDTH_KEY,
    collapsedKey: SIDEBAR_COLLAPSED_KEY,
    initialWidth: storedSidebarWidth,
    initialCollapsed: storedSidebarCollapsed,
    defaultWidth: SIDEBAR_DEFAULT_WIDTH,
    snapClosedWidth: SIDEBAR_SNAP_WIDTH,
    reopenWidth: SIDEBAR_SNAP_WIDTH,
    clampWidth: clampSidebarWidth
  })
  const [sidebarPeekOpen, setSidebarPeekOpen] = useState(false)
  const sidebarPeekOpenTimerRef = useRef<number | null>(null)
  const sidebarPeekCloseTimerRef = useRef<number | null>(null)
  const [notice, setNotice] = useState<string | null>(null)
  const { handleSignOut } = useShellSignOut(user, prefix, () => setDrawerOpen(false), setNotice)
  const [focusRequested, setFocusRequested] = useState(false)
  useEffect(() => {
    if (!user || inOnboarding) return
    function focusSearch(event: Event) {
      event.preventDefault()
      if (!isDesktopSidebarViewport) setDrawerOpen(true)
      else if (sidebarSplitter.collapsed) sidebarSplitter.toggleCollapsed()
      setFocusRequested(true)
    }
    window.addEventListener("syrus:focus-sidebar-search", focusSearch)
    return () => window.removeEventListener("syrus:focus-sidebar-search", focusSearch)
  }, [user, inOnboarding, isDesktopSidebarViewport, sidebarSplitter])
  useEffect(() => {
    if (!focusRequested) return
    const input = document.querySelector<HTMLInputElement>(isDesktopSidebarViewport ? "[data-workspace-search=desktop]" : "[data-workspace-search=mobile]")
    input?.focus()
    input?.select()
    setFocusRequested(false)
  }, [focusRequested, isDesktopSidebarViewport])
  const [bugReportAttachments, setBugReportAttachments] = useState<BugReportOptionalAttachment[]>([])
  const [groupChatPickerOpen, setGroupChatPickerOpen] = useState(false)
  const [groupChatCreating, setGroupChatCreating] = useState(false)
  const [groupChatError, setGroupChatError] = useState<string | null>(null)
  const [startingChat, setStartingChat] = useState(false)
  const appViewportStyle = useRootVisualViewportStyle()
  const bugReportRef = useRef<BugReportButtonHandle | null>(null)
  const openBugReport = useCallback((options?: BugReportOpenOptions) => {
    bugReportRef.current?.open(options)
  }, [])
  const registerBugReportAttachments = useCallback((attachments: BugReportOptionalAttachment[]) => {
    setBugReportAttachments(attachments)
    return () => setBugReportAttachments((current) => (current === attachments ? [] : current))
  }, [])
  const bugReportContextValue = useMemo(() => ({ openBugReport, registerBugReportAttachments }), [openBugReport, registerBugReportAttachments])

  const pageContent = redirectsToSetup(data, normalizedPath) ? <Navigate replace to={`${prefix}/onboarding`} /> : (children ?? <Outlet />)

  const sidebarPluginPages = useQuery({
    queryKey: ["sidebar", "plugin_pages"],
    queryFn: fetchSidebarPluginPages,
    staleTime: Infinity,
    enabled: Boolean(user)
  })
  const sidebarNavContext = useMemo(
    () => ({
      featureFlags: data?.feature_flags ?? {},
      teamUserCount: data?.team_user_count ?? 0
    }),
    [data?.feature_flags, data?.team_user_count]
  )
  const navBadges = useSidebarNavBadges(sidebarPluginPages.data?.pages ?? [], Boolean(user) && !sidebarSplitter.collapsed)
  const sidebarNavOrder = data?.current_user?.sidebar_nav_order ?? EMPTY_SIDEBAR_NAV_ORDER
  const sidebarNavHidden = data?.current_user?.sidebar_nav_hidden ?? EMPTY_SIDEBAR_NAV_ORDER
  const mergedSidebarNavItems = useMemo(
    () =>
      applySidebarNavHidden(
        applySidebarNavOrder(buildSidebarNavItems(sidebarNavContext, sidebarPluginPages.data?.pages ?? [], t), sidebarNavOrder),
        sidebarNavHidden
      ),
    [sidebarNavContext, sidebarPluginPages.data, sidebarNavOrder, sidebarNavHidden, t]
  )
  // Go to… reads definitions before personal hiding: a hidden sidebar entry stays reachable.
  const allSidebarNavItems = useMemo(
    () => applySidebarNavOrder(buildSidebarNavItems(sidebarNavContext, sidebarPluginPages.data?.pages ?? [], t), sidebarNavOrder),
    [sidebarNavContext, sidebarPluginPages.data, sidebarNavOrder, t]
  )
  const shortcutPreference = useShortcutPreference(user)
  const [goToOpen, setGoToOpen] = useState(false)
  const hiddenSidebarNavItems = useMemo(() => {
    const hiddenIds = new Set(sidebarNavHidden.filter((id) => id !== "dashboard"))
    return applySidebarNavOrder(buildSidebarNavItems(sidebarNavContext, sidebarPluginPages.data?.pages ?? [], t), sidebarNavOrder).filter((item) =>
      hiddenIds.has(item.id)
    )
  }, [sidebarNavContext, sidebarPluginPages.data, sidebarNavOrder, sidebarNavHidden, t])
  const reorderSidebarNav = useMutation({
    mutationFn: updateSidebarNavOrder,
    // Optimistic: apply the requested order/hidden immediately, roll back on
    // error, and reconcile with the server's answer on success.
    onMutate: async (update) => {
      await queryClient.cancelQueries({ queryKey: ["bootstrap"] })
      const previous = queryClient.getQueryData<BootstrapPayload>(["bootstrap"])
      const next = Array.isArray(update) ? { order: update } : update
      queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) => {
        if (!current?.current_user) return current

        return {
          ...current,
          current_user: {
            ...current.current_user,
            sidebar_nav_order: next.order ?? current.current_user.sidebar_nav_order,
            sidebar_nav_hidden: next.hidden ?? current.current_user.sidebar_nav_hidden
          }
        }
      })
      return { previous }
    },
    onError: (_error, update, context) => {
      if (!context?.previous?.current_user) return

      const failed = Array.isArray(update) ? { order: update } : update
      queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) => {
        if (!current?.current_user) return current

        return {
          ...current,
          current_user: {
            ...current.current_user,
            sidebar_nav_order: failed.order ? context.previous!.current_user!.sidebar_nav_order : current.current_user.sidebar_nav_order,
            sidebar_nav_hidden: failed.hidden ? context.previous!.current_user!.sidebar_nav_hidden : current.current_user.sidebar_nav_hidden
          }
        }
      })
    },
    onSuccess: (payload, update) => {
      const saved = Array.isArray(update) ? { order: update } : update
      queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) => {
        if (!current?.current_user) return current

        return {
          ...current,
          current_user: {
            ...current.current_user,
            sidebar_nav_order: saved.order ? payload.sidebar_nav_order : current.current_user.sidebar_nav_order,
            sidebar_nav_hidden: saved.hidden ? payload.sidebar_nav_hidden : current.current_user.sidebar_nav_hidden
          }
        }
      })
    }
  })
  const toSidebarNavItem = (item: (typeof mergedSidebarNavItems)[number]) => ({
    id: item.id,
    label: item.label,
    to: `${prefix}${item.to}`,
    rawTo: item.to,
    active: sidebarNavItemActive(item, normalizedPath),
    icon: item.icon,
    smartFolderApiPath: item.smartFolderApiPath,
    smartFolderSubject: item.smartFolderSubject,
    smartFolderAllLink: item.smartFolderAllLink,
    ...(navBadges[item.id] === undefined ? {} : { badge: navBadges[item.id] })
  })
  const primaryNavItems = useMemo(() => mergedSidebarNavItems.map(toSidebarNavItem), [mergedSidebarNavItems, navBadges, normalizedPath, prefix])
  const hiddenPrimaryNavItems = useMemo(() => hiddenSidebarNavItems.map(toSidebarNavItem), [hiddenSidebarNavItems, navBadges, normalizedPath, prefix])
  const mobileChatHeaderAutoHideActive = Boolean(user?.mobile_chat_auto_hide_header && isMobileLayeredChromePage && !drawerOpen && !inOnboarding)
  const mobileChatHeaderHideDistance = Math.max(MOBILE_CHAT_APP_HEADER_FALLBACK_HEIGHT, mobileChatAppHeaderHeight + mobileChatContentHeaderHeight)
  const mobileChatHeaderHidden = mobileChatHeaderOffset >= mobileChatHeaderHideDistance - 1
  const mobileChatTopInset = isMobileChatPage ? mobileChatContentHeaderHeight : 0
  const mobileChromeVisibleTopInset = isMobileLayeredChromePage
    ? Math.max(0, mobileChatAppHeaderHeight + mobileChatContentHeaderHeight - mobileChatHeaderOffset)
    : 0
  const mobileChatAppContentStyle = isMobileLayeredChromePage
    ? ({
        "--mobile-chat-app-header-height": `${mobileChatAppHeaderHeight}px`,
        "--mobile-chrome-top-overlap-height": `${mobileChatAppHeaderHeight}px`,
        "--mobile-chrome-visible-top-inset": `${mobileChromeVisibleTopInset}px`
      } as CSSProperties)
    : undefined
  const revealMobileChatHeader = useCallback(() => {
    setMobileChatHeaderOffset(0)
  }, [])
  const hideMobileChatHeader = useCallback(() => {
    if (!mobileChatHeaderAutoHideActive) return

    setMobileChatHeaderOffset(mobileChatHeaderHideDistance)
  }, [mobileChatHeaderAutoHideActive, mobileChatHeaderHideDistance])
  const setMobileChatHeaderContentHeight = useCallback((height: number) => {
    setMobileChatContentHeaderHeight(Math.max(0, Math.round(height)))
  }, [])
  const reportMobileChatScrollDelta = useCallback(
    (delta: number) => {
      if (!mobileChatHeaderAutoHideActive || !Number.isFinite(delta) || Math.abs(delta) < CHAT_MOBILE_HEADER_SCROLL_DELTA_THRESHOLD_PX) return

      setMobileChatHeaderOffset(delta > 0 ? mobileChatHeaderHideDistance : 0)
    },
    [mobileChatHeaderAutoHideActive, mobileChatHeaderHideDistance]
  )
  const mobileChatHeaderContext = useMemo(
    () => ({
      autoHideEnabled: mobileChatHeaderAutoHideActive,
      hidden: mobileChatHeaderHidden,
      hideHeader: hideMobileChatHeader,
      offset: mobileChatHeaderOffset,
      reportScrollDelta: reportMobileChatScrollDelta,
      revealHeader: revealMobileChatHeader,
      setContentHeight: setMobileChatHeaderContentHeight,
      topInset: mobileChatTopInset,
      visibleTopInset: mobileChromeVisibleTopInset
    }),
    [
      hideMobileChatHeader,
      mobileChatHeaderAutoHideActive,
      mobileChatHeaderHidden,
      mobileChatHeaderOffset,
      mobileChatTopInset,
      mobileChromeVisibleTopInset,
      reportMobileChatScrollDelta,
      revealMobileChatHeader,
      setMobileChatHeaderContentHeight
    ]
  )

  const markMobileLayeredChromeScrollIntent = useCallback(() => {
    mobileLayeredChromeUserScrollAtRef.current = Date.now()
  }, [])

  const handleMobileLayeredChromeWheel = useCallback(
    (event: ReactWheelEvent<HTMLDivElement>) => {
      if (event.deltaY !== 0) markMobileLayeredChromeScrollIntent()
    },
    [markMobileLayeredChromeScrollIntent]
  )

  const handleMobileLayeredChromeTouchMove = useCallback(() => {
    markMobileLayeredChromeScrollIntent()
  }, [markMobileLayeredChromeScrollIntent])

  const handleMobileLayeredChromeScroll = useCallback(
    (event: ReactUIEvent<HTMLDivElement>) => {
      if (!mobileChatHeaderAutoHideActive || isMobileChatPage) return

      const scrollPane = event.currentTarget
      const previousScrollTop = mobileLayeredChromeScrollTopRef.current
      const nextScrollTop = Math.max(0, scrollPane.scrollTop)
      mobileLayeredChromeScrollTopRef.current = nextScrollTop
      if (nextScrollTop <= 0) {
        revealMobileChatHeader()
        return
      }

      const delta = nextScrollTop - previousScrollTop
      if (Math.abs(delta) < CHAT_MOBILE_HEADER_SCROLL_DELTA_THRESHOLD_PX) return
      if (Date.now() - mobileLayeredChromeUserScrollAtRef.current > 250) return

      reportMobileChatScrollDelta(delta)
    },
    [isMobileChatPage, mobileChatHeaderAutoHideActive, reportMobileChatScrollDelta, revealMobileChatHeader]
  )

  useLayoutEffect(() => {
    const node = mobileAppHeaderRef.current
    if (!node || typeof ResizeObserver === "undefined") return

    const updateHeight = () => {
      const measuredHeight = Math.round(node.getBoundingClientRect().height)
      setMobileChatAppHeaderHeight(measuredHeight > 0 ? measuredHeight : MOBILE_CHAT_APP_HEADER_FALLBACK_HEIGHT)
    }
    updateHeight()
    const observer = new ResizeObserver(updateHeight)
    observer.observe(node)
    return () => observer.disconnect()
  }, [])

  useEffect(() => {
    if (!mobileChatHeaderAutoHideActive) setMobileChatHeaderOffset(0)
  }, [mobileChatHeaderAutoHideActive])

  useEffect(() => {
    setMobileChatHeaderOffset((current) => Math.min(current, mobileChatHeaderHideDistance))
  }, [mobileChatHeaderHideDistance])

  useEffect(() => {
    setMobileChatHeaderOffset(0)
    setMobileChatContentHeaderHeight(0)
    mobileLayeredChromeScrollTopRef.current = 0
    mobileLayeredChromeUserScrollAtRef.current = 0
  }, [activeChatId, isDesktopSidebarViewport, isJobReviewPage])

  const navItems: SidebarNavItem[] = useMemo(
    () =>
      user
        ? [
            ...(inOnboarding
              ? [
                  {
                    id: "setup",
                    label: t("nav:setup"),
                    to: `${prefix}/onboarding`,
                    rawTo: "/onboarding",
                    active: normalizedPath === "/onboarding",
                    icon: <SetupIcon />,
                    smartFolderApiPath: null,
                    smartFolderSubject: null,
                    smartFolderAllLink: undefined
                  }
                ]
              : []),
            ...(tabsHidden ? [] : primaryNavItems)
          ]
        : [],
    [user, inOnboarding, tabsHidden, primaryNavItems, prefix, normalizedPath, t]
  )

  async function startChat(repositoryId?: number | null) {
    if (normalizedPath === "/chats/new") return
    if (startingChat) return

    const useDefaultRepository = repositoryId === undefined
    setStartingChat(true)
    setDrawerOpen(false)
    try {
      const unstartedChat = useDefaultRepository ? firstUnstartedChatInRecentCaches(queryClient) : null
      if (unstartedChat) {
        navigate(withRoutePrefix(unstartedChat.chat_path, prefix))
        return
      }

      const created = await createEmptyChat(useDefaultRepository ? undefined : repositoryId)
      updateRecentChatCache(queryClient, created.chat, { prepend: true })
      navigate(withRoutePrefix(created.redirect_to, prefix))
    } catch (_error) {
      setNotice(t("chat:unable_to_start"))
    } finally {
      setStartingChat(false)
    }
  }

  function startGroupChat() {
    setDrawerOpen(false)
    setGroupChatError(null)
    setGroupChatPickerOpen(true)
  }

  async function confirmGroupChat(userIds: number[]) {
    setGroupChatCreating(true)
    setGroupChatError(null)
    try {
      const created = await createGroupChat(userIds, null)
      updateRecentChatCache(queryClient, created.chat, { prepend: true })
      setGroupChatPickerOpen(false)
      navigate(withRoutePrefix(created.redirect_to, prefix))
    } catch (_error) {
      setGroupChatError(t("chat:unable_to_start"))
    } finally {
      setGroupChatCreating(false)
    }
  }

  useEffect(() => {
    if (!sidebarSplitter.collapsed) setSidebarPeekOpen(false)
  }, [sidebarSplitter.collapsed])

  useEffect(
    () => () => {
      if (sidebarPeekOpenTimerRef.current != null) window.clearTimeout(sidebarPeekOpenTimerRef.current)
      if (sidebarPeekCloseTimerRef.current != null) window.clearTimeout(sidebarPeekCloseTimerRef.current)
    },
    []
  )

  function clearSidebarPeekTimer(ref: MutableRefObject<number | null>) {
    if (ref.current == null) return

    window.clearTimeout(ref.current)
    ref.current = null
  }

  function openSidebarPeekSoon() {
    if (!sidebarSplitter.collapsed) return

    clearSidebarPeekTimer(sidebarPeekCloseTimerRef)
    clearSidebarPeekTimer(sidebarPeekOpenTimerRef)
    sidebarPeekOpenTimerRef.current = window.setTimeout(() => {
      setSidebarPeekOpen(true)
      sidebarPeekOpenTimerRef.current = null
    }, 350)
  }

  function closeSidebarPeekSoon() {
    clearSidebarPeekTimer(sidebarPeekOpenTimerRef)
    clearSidebarPeekTimer(sidebarPeekCloseTimerRef)
    sidebarPeekCloseTimerRef.current = window.setTimeout(() => {
      setSidebarPeekOpen(false)
      sidebarPeekCloseTimerRef.current = null
    }, 150)
  }

  function keepSidebarPeekOpen() {
    clearSidebarPeekTimer(sidebarPeekCloseTimerRef)
  }

  const sidebarPeekInertAttributes = sidebarPeekOpen ? {} : { inert: "" }

  // A resolved public bootstrap omits signed-in chrome and keyboard handling.
  // The inert context keeps route-local shortcut hooks composable without
  // installing registrations or a global keydown listener.
  if (data?.current_user === null) {
    return (
      <InactiveShortcutsProvider>
        <ThemeProvider colorTheme={null} theme="system">
          <ApiVersionBanner />
          {pageContent}
          <BuildBadge builtAt={data.app?.built_at} revision={data.app?.revision} version={data.app?.version} />
        </ThemeProvider>
      </InactiveShortcutsProvider>
    )
  }

  if (new URLSearchParams(location.search).get("syrus_presentation") === "embedded") {
    return (
      <ShortcutsProvider>
        <ThemeProvider colorTheme={user?.color_theme ?? null} theme={user?.theme ?? "system"}>
          <ApiVersionBanner />
          <div className="h-[100dvh] overflow-auto bg-gray-50 text-gray-900 dark:bg-gray-900 dark:text-white" data-testid="embedded-presentation-root">
            {pageContent}
          </div>
        </ThemeProvider>
      </ShortcutsProvider>
    )
  }

  function desktopTrigger(collapsed: boolean) {
    if (!isDesktopSidebarViewport || !user || inOnboarding) return null
    return <GoToTrigger collapsed={collapsed} shortcutEnabled={shortcutPreference.enabled} onOpen={() => setGoToOpen(true)} />
  }

  return (
    <ShortcutsProvider>
      <ThemeProvider colorTheme={user?.color_theme ?? null} theme={user?.theme ?? "system"}>
        <BugReportContext.Provider value={bugReportContextValue}>
          <ActivityProvider prefix={prefix}>
            <ApiVersionBanner />
            <GlobalShortcutsHelp />
            {user && !inOnboarding ? (
              <ShortcutPreference.Provider value={shortcutPreference}>
                <WorkspaceOwner
                  prefix={prefix}
                  sidebar={() => (isDesktopSidebarViewport ? sidebarSplitter.toggleCollapsed() : setDrawerOpen((value) => !value))}
                  go={() => setGoToOpen(true)}
                  bug={openBugReport}
                  signOut={handleSignOut}
                />
                <GoToLauncher
                  admin={Boolean(user.admin)}
                  featureFlags={data?.feature_flags ?? {}}
                  manifest={data?.go_to}
                  navigate={navigate}
                  onOpenChange={setGoToOpen}
                  open={goToOpen}
                  pathname={location.pathname}
                  search={location.search}
                  prefix={prefix}
                  sidebarItems={allSidebarNavItems}
                  sidebarPages={sidebarPluginPages.data?.pages ?? []}
                />
              </ShortcutPreference.Provider>
            ) : null}
            {user ? <GlobalBugReportShortcut onOpenBugReport={openBugReport} /> : null}
            <div
              className="app-chrome flex h-[var(--syrus-app-viewport-height,100dvh)] overflow-hidden bg-gray-50 text-gray-900 dark:bg-gray-900 dark:text-white"
              data-testid="app-chrome-root"
              data-sidebar-search-available={user && !inOnboarding ? "true" : undefined}
              style={appViewportStyle}
            >
              <aside
                className={`relative hidden shrink-0 transition-[width] duration-200 ease-out lg:flex ${sidebarSplitter.collapsed ? "overflow-visible" : ""}`}
                data-testid="desktop-sidebar"
                style={{ width: `${sidebarSplitter.collapsed ? SIDEBAR_COLLAPSED_WIDTH : sidebarSplitter.width}px` }}
                {...(isDesktopSidebarViewport ? {} : { "data-html2canvas-ignore": true })}
              >
                <SidebarContent
                  collapsed={sidebarSplitter.collapsed}
                  goToTrigger={desktopTrigger(sidebarSplitter.collapsed)}
                  dashboardSubnavEnabled={isDesktopSidebarViewport}
                  featureFlags={data?.feature_flags ?? {}}
                  navItems={navItems}
                  onCloseDrawer={() => setDrawerOpen(false)}
                  onNotice={setNotice}
                  onOpenBugReport={openBugReport}
                  hiddenNavIds={sidebarNavHidden}
                  hiddenNavItems={hiddenPrimaryNavItems}
                  onReorderNavItems={reorderSidebarNav.mutate}
                  onSetNavHidden={(hidden) => reorderSidebarNav.mutate({ hidden })}
                  onStartChat={startChat}
                  onStartGroupChat={startGroupChat}
                  prefix={prefix}
                  showTeamProfile={(data?.team_user_count || 0) > 1}
                  startingChat={startingChat}
                  user={user}
                  unreadNotificationsCount={data?.unread_notifications_count ?? 0}
                  onHoverStart={openSidebarPeekSoon}
                  onHoverEnd={closeSidebarPeekSoon}
                />
                {sidebarSplitter.collapsed ? (
                  <div
                    {...sidebarPeekInertAttributes}
                    aria-hidden={!sidebarPeekOpen}
                    className={`absolute bottom-0 left-0 top-0 z-30 shadow-xl transition-all duration-200 ease-out ${sidebarPeekOpen ? "translate-x-0 opacity-100" : "-translate-x-4 opacity-0 pointer-events-none"}`}
                    data-testid="sidebar-peek"
                    onMouseEnter={keepSidebarPeekOpen}
                    onMouseLeave={closeSidebarPeekSoon}
                    style={{ width: `${sidebarSplitter.width}px` }}
                  >
                    <SidebarContent
                      collapsed={false}
                      goToTrigger={sidebarPeekOpen ? desktopTrigger(false) : null}
                      dashboardSubnavEnabled={isDesktopSidebarViewport}
                      featureFlags={data?.feature_flags ?? {}}
                      navItems={navItems}
                      onCloseDrawer={() => setDrawerOpen(false)}
                      onNotice={setNotice}
                      onOpenBugReport={openBugReport}
                      hiddenNavIds={sidebarNavHidden}
                      hiddenNavItems={hiddenPrimaryNavItems}
                      onReorderNavItems={reorderSidebarNav.mutate}
                      onSetNavHidden={(hidden) => reorderSidebarNav.mutate({ hidden })}
                      onStartChat={startChat}
                      onStartGroupChat={startGroupChat}
                      prefix={prefix}
                      searchShortcutsEnabled={sidebarPeekOpen}
                      showTeamProfile={(data?.team_user_count || 0) > 1}
                      startingChat={startingChat}
                      user={user}
                      unreadNotificationsCount={data?.unread_notifications_count ?? 0}
                    />
                  </div>
                ) : null}
                <div
                  aria-label={t("nav:resize_sidebar")}
                  aria-orientation="vertical"
                  aria-valuemax={SIDEBAR_MAX_WIDTH}
                  aria-valuemin={SIDEBAR_COLLAPSED_WIDTH}
                  aria-valuenow={sidebarSplitter.collapsed ? SIDEBAR_COLLAPSED_WIDTH : Math.round(sidebarSplitter.width)}
                  className="absolute inset-y-0 -right-1 z-40 w-2 cursor-col-resize rounded-sm outline-none transition-colors hover:bg-brand/30 focus-visible:bg-brand/40"
                  onClick={sidebarSplitter.toggleCollapsed}
                  onKeyDown={sidebarSplitter.resizeWithKeyboard}
                  onMouseDown={sidebarSplitter.beginResize}
                  role="separator"
                  tabIndex={0}
                />
              </aside>

              {drawerOpen ? (
                <div className="fixed inset-0 z-40 bg-white dark:bg-gray-950 lg:hidden">
                  <SidebarContent
                    collapsed={false}
                    dashboardSubnavEnabled={false}
                    featureFlags={data?.feature_flags ?? {}}
                    navItems={navItems}
                    onCloseDrawer={() => setDrawerOpen(false)}
                    onNotice={setNotice}
                    onOpenBugReport={openBugReport}
                    hiddenNavIds={sidebarNavHidden}
                    hiddenNavItems={hiddenPrimaryNavItems}
                    onReorderNavItems={reorderSidebarNav.mutate}
                    onSetNavHidden={(hidden) => reorderSidebarNav.mutate({ hidden })}
                    onStartChat={startChat}
                    onStartGroupChat={startGroupChat}
                    prefix={prefix}
                    mobileDrawer
                    showTeamProfile={(data?.team_user_count || 0) > 1}
                    startingChat={startingChat}
                    user={user}
                    unreadNotificationsCount={data?.unread_notifications_count ?? 0}
                  />
                </div>
              ) : null}

              <div className="flex min-w-0 flex-1 flex-col">
                {/* A scroll container, not a landmark. Routes render their own labeled
          <main> (Page.Root, RepositoryPageShell, and friends), which is what
          getByRole("main", { name }) finds and what screen readers announce;
          a <main> here nested a second one inside it on every page, which is
          invalid and made locator("main") ambiguous. */}
                <div
                  className={`min-h-0 min-w-0 flex-1 ${isMobileChatPage ? "relative flex flex-col overflow-hidden" : "overflow-auto"}`}
                  data-testid="app-scroll-pane"
                  onScroll={isMobileLayeredChromePage ? handleMobileLayeredChromeScroll : undefined}
                  onTouchMove={isMobileLayeredChromePage ? handleMobileLayeredChromeTouchMove : undefined}
                  onWheel={isMobileLayeredChromePage ? handleMobileLayeredChromeWheel : undefined}
                  style={mobileChatAppContentStyle}
                >
                  {mobileChatHeaderAutoHideActive && mobileChatHeaderHidden ? (
                    <button
                      aria-label={t("nav:open_sidebar")}
                      className={`${HIDDEN_MOBILE_CHAT_HEADER_BUTTON_LAYOUT_CLASS} ${HIDDEN_MOBILE_CHAT_HEADER_BUTTON_TONE_CLASS}`}
                      data-testid="mobile-chat-hidden-header-sidebar-button"
                      onClick={() => {
                        revealMobileChatHeader()
                        setDrawerOpen(true)
                      }}
                      type="button"
                    >
                      <MenuIcon />
                    </button>
                  ) : null}
                  <div
                    className={`${isMobileChatPage ? "absolute" : "sticky"} ${MOBILE_CHROME_BOTTOM_OVERLAP_CLASS} ${MOBILE_CHROME_SURFACE_CLASS} left-0 right-0 top-0 z-20 flex w-full max-w-[100vw] shrink-0 items-center justify-between gap-3 overflow-hidden border-b border-gray-200 px-4 py-3 dark:border-gray-800 lg:hidden ${mobileChatHeaderAutoHideActive && !reducedMotion ? "transition-[transform,opacity] duration-150 ease-out" : ""}`}
                    data-testid="mobile-app-header"
                    ref={mobileAppHeaderRef}
                    style={
                      mobileChatHeaderAutoHideActive
                        ? {
                            opacity: mobileChatHeaderHidden ? 0 : 1,
                            transform: `translateY(-${mobileChatHeaderOffset}px)`
                          }
                        : undefined
                    }
                  >
                    <div className="flex min-w-0 items-center gap-2">
                      <button
                        aria-label={t("nav:open_sidebar")}
                        className="inline-flex min-h-[44px] min-w-0 items-center gap-2 text-lg font-semibold text-gray-900 hover:text-brand dark:text-white"
                        onClick={() => setDrawerOpen(true)}
                        type="button"
                      >
                        <MenuIcon />
                        <SyrusBrand showTestChannelMarker={!drawerOpen} />
                      </button>
                    </div>
                    <div className="flex items-center gap-1">
                      {!isDesktopSidebarViewport && user && !inOnboarding ? <GoToTrigger touch onOpen={() => setGoToOpen(true)} /> : null}
                      <BugReportTriggerButton onClick={() => openBugReport()} />
                      {user ? <ConnectionStatusButton prefix={prefix} /> : null}
                      {user ? <PermissionInboxDrawer prefix={prefix} /> : null}
                      {user ? <QuestionInboxDrawer prefix={prefix} /> : null}
                      {user ? <NotificationsBell initialUnreadCount={data?.unread_notifications_count ?? 0} prefix={prefix} /> : null}
                    </div>
                  </div>
                  {isMobileChatPage ? (
                    <div className="flex min-h-0 flex-1 flex-col" data-testid="mobile-chat-content-shell">
                      <SystemAlertsBanner alerts={data?.system_alerts} prefix={prefix} />
                      <FlashBanner flash={data?.flash} />
                      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
                      <MobileChromeContext.Provider value={mobileChatHeaderContext}>
                        <div className="flex min-h-0 flex-1 flex-col">{pageContent}</div>
                      </MobileChromeContext.Provider>
                    </div>
                  ) : showAdminSubnav ? (
                    <>
                      <SystemAlertsBanner alerts={data?.system_alerts} prefix={prefix} />
                      <FlashBanner flash={data?.flash} />
                      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
                      <div className="flex min-h-full min-w-0">
                        <AdminNav featureFlags={data?.feature_flags || {}} normalizedPath={normalizedPath} prefix={prefix}>
                          {pageContent}
                        </AdminNav>
                      </div>
                    </>
                  ) : (
                    <>
                      <SystemAlertsBanner alerts={data?.system_alerts} prefix={prefix} />
                      <FlashBanner flash={data?.flash} />
                      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
                      <MobileChromeContext.Provider value={mobileChatHeaderContext}>{pageContent}</MobileChromeContext.Provider>
                    </>
                  )}
                  {showQuote ? <PubliliusSyrusFooter quote={quote} /> : null}
                </div>
              </div>
              {user ? (
                <BugReportButton
                  bugReportMode={data?.app?.bug_report_mode ?? null}
                  chatId={activeChatId}
                  context={bugReportContext(location.pathname)}
                  featureFlags={data?.feature_flags}
                  onChatStarted={(redirectTo) => navigate(withRoutePrefix(redirectTo, prefix))}
                  pageAttachments={bugReportAttachments}
                  ref={bugReportRef}
                  reportIssueRepoSlug={data?.app?.report_issue_repo_slug ?? null}
                />
              ) : null}
              <BuildBadge builtAt={data?.app?.built_at} revision={data?.app?.revision} version={data?.app?.version} />
              {activeChatId != null ? <ToolPresentationModal chatId={String(activeChatId)} prefix={prefix} /> : null}
              {groupChatPickerOpen ? (
                <ParticipantPickerModal
                  confirmLabel={t("chat:group_picker_create_button")}
                  error={groupChatError}
                  onCancel={() => setGroupChatPickerOpen(false)}
                  onConfirm={confirmGroupChat}
                  submitting={groupChatCreating}
                  title={t("chat:group_picker_title_create")}
                />
              ) : null}
            </div>
          </ActivityProvider>
        </BugReportContext.Provider>
      </ThemeProvider>
    </ShortcutsProvider>
  )
}

function GlobalShortcutsHelp() {
  const { t } = useTranslation("nav")
  const [helpOpen, setHelpOpen] = useState(false)

  useShortcut("?", () => setHelpOpen(true), {
    description: t("nav:shortcuts.open_help"),
    group: t("nav:shortcuts.group_global"),
    groupOrder: 0
  })

  return <ShortcutsHelpModal onClose={() => setHelpOpen(false)} open={helpOpen} />
}

function GlobalBugReportShortcut({ onOpenBugReport }: { onOpenBugReport: () => void }) {
  const { t } = useTranslation("nav")

  useShortcut(
    "mod+b",
    (event) => {
      event.preventDefault()
      onOpenBugReport()
    },
    {
      allowWhileTyping: true,
      description: t("nav:shortcuts.report_bug"),
      group: t("nav:shortcuts.group_global"),
      groupOrder: 0
    }
  )

  return null
}

function BugReportTriggerButton({ onClick }: { onClick: () => void }) {
  const { t } = useT("common")
  return (
    <button
      aria-label={t("bug_report.title")}
      className="inline-flex h-9 w-9 items-center justify-center rounded text-gray-700 hover:bg-gray-100 hover:text-brand dark:text-gray-300 dark:hover:bg-gray-800"
      onClick={onClick}
      title={t("bug_report.title")}
      type="button"
    >
      <BugIcon />
    </button>
  )
}

function SidebarHeader({
  collapsed,
  goToTrigger,
  mobileDrawer,
  onCloseDrawer,
  onOpenBugReport,
  prefix,
  unreadNotificationsCount,
  user
}: {
  collapsed: boolean
  goToTrigger?: ReactNode
  mobileDrawer: boolean
  onCloseDrawer: () => void
  onOpenBugReport: () => void
  prefix: string
  unreadNotificationsCount: number
  user: BootstrapPayload["current_user"] | undefined
}) {
  const { t } = useTranslation("nav")
  const containerRef = useRef<HTMLDivElement>(null)
  const moreTriggerRef = useRef<HTMLButtonElement>(null)
  const menuRef = useRef<HTMLDivElement>(null)
  const hiddenActionsRef = useRef<HTMLDivElement>(null)
  const [measuredMode, setMeasuredMode] = useState<SidebarHeaderMode>("wide")
  const [menuOpen, setMenuOpen] = useState(false)
  const connection = useConnectionContext()
  const { blockedCount, pendingCount } = usePendingApprovals()
  const questionCount = useOpenAgentQuestions().data?.questions?.length ?? 0
  const attentionCount = unreadNotificationsCount + pendingCount + questionCount
  const mode: SidebarHeaderMode = collapsed ? "overflow" : mobileDrawer ? "wide" : measuredMode

  useLayoutEffect(() => {
    const node = containerRef.current
    if (!node || collapsed || mobileDrawer) return
    const updateMode = (width: number) => {
      if (width <= 0) return
      setMeasuredMode(width >= SIDEBAR_HEADER_WIDE_MIN_WIDTH ? "wide" : width >= SIDEBAR_HEADER_ACTIONS_MIN_WIDTH ? "compact-brand" : "overflow")
    }
    updateMode(node.getBoundingClientRect().width)
    if (typeof ResizeObserver === "undefined") return
    const observer = new ResizeObserver((entries) => updateMode(entries[0]?.contentRect.width ?? node.getBoundingClientRect().width))
    observer.observe(node)
    return () => observer.disconnect()
  }, [collapsed, mobileDrawer])

  useEffect(() => {
    if (!menuOpen) return
    menuRef.current?.querySelector<HTMLElement>("[role=menuitem]")?.focus()
    function dismiss(event: KeyboardEvent | PointerEvent) {
      if (event instanceof KeyboardEvent && event.key !== "Escape") return
      if (event instanceof PointerEvent && (menuRef.current?.contains(event.target as Node) || moreTriggerRef.current?.contains(event.target as Node))) return
      setMenuOpen(false)
      if (event instanceof KeyboardEvent) moreTriggerRef.current?.focus()
    }
    window.addEventListener("keydown", dismiss)
    window.addEventListener("pointerdown", dismiss)
    return () => {
      window.removeEventListener("keydown", dismiss)
      window.removeEventListener("pointerdown", dismiss)
    }
  }, [menuOpen])

  useEffect(() => {
    if (mode !== "overflow") setMenuOpen(false)
  }, [mode])

  const actions = (
    <>
      {user ? <BugReportTriggerButton onClick={onOpenBugReport} /> : null}
      {user ? <ConnectionStatusButton onNavigate={onCloseDrawer} portalPopover={mode === "overflow"} prefix={prefix} /> : null}
      {user ? <PermissionInboxDrawer onNavigate={onCloseDrawer} prefix={prefix} /> : null}
      {user ? <QuestionInboxDrawer onNavigate={onCloseDrawer} prefix={prefix} /> : null}
      {user ? (
        <NotificationsBell initialUnreadCount={unreadNotificationsCount} onNavigate={onCloseDrawer} portalPopover={mode === "overflow"} prefix={prefix} />
      ) : null}
    </>
  )

  function invokeHiddenAction(index: number) {
    hiddenActionsRef.current?.querySelectorAll<HTMLElement>("button, a")[index]?.click()
    setMenuOpen(false)
  }

  return (
    <div className={`sidebar-header shrink-0 border-b border-gray-200 py-4 dark:border-gray-800 ${collapsed ? "px-0" : mobileDrawer ? "px-4" : "px-2"}`}>
      <div className={`flex items-center gap-3 ${collapsed ? "justify-center" : "justify-between"}`} data-sidebar-header-mode={mode} ref={containerRef}>
        <div className={`flex min-w-0 items-center gap-2 ${collapsed ? "justify-center" : ""}`}>
          <span aria-hidden="true" className="text-gray-900 dark:text-white lg:hidden">
            <MenuIcon />
          </span>
          <Link
            className="shrink-0 text-lg font-semibold text-gray-900 dark:text-white"
            onClick={onCloseDrawer}
            to={prefix || "/"}
            title={collapsed ? "Syrus" : undefined}
          >
            <SyrusBrand markOnly={collapsed || mode !== "wide"} />
          </Link>
        </div>
        {collapsed ? null : mode === "overflow" && user ? (
          <div className="relative flex shrink-0 items-center gap-1">
            {goToTrigger}
            <button
              aria-expanded={menuOpen}
              aria-haspopup="menu"
              aria-label={t("sidebar_actions.more_status", { count: attentionCount, status: t(`connection_status.${connection.status}.title`) })}
              className="relative inline-flex h-9 w-9 items-center justify-center rounded text-text-secondary hover:bg-surface-raised hover:text-brand-emphasis"
              onClick={() => setMenuOpen((open) => !open)}
              ref={moreTriggerRef}
              type="button"
            >
              <span aria-hidden="true" className="text-xl leading-none">
                …
              </span>
              {attentionCount > 0 ? (
                <span className="absolute -right-1 -top-1 min-w-5 rounded-full bg-warning px-1.5 py-0.5 text-center text-2xs font-semibold leading-none text-surface">
                  {attentionCount > 9 ? "9+" : attentionCount}
                </span>
              ) : null}
              {attentionCount === 0 && (connection.status === "reconnecting" || blockedCount > 0) ? (
                <span aria-hidden="true" className="absolute right-1 top-1 h-2.5 w-2.5 rounded-full bg-warning ring-2 ring-surface" />
              ) : null}
            </button>
            {menuOpen ? (
              <div
                className="absolute right-0 top-full z-40 mt-2 w-48 rounded border border-border bg-surface py-1 text-sm shadow-lg"
                ref={menuRef}
                role="menu"
              >
                {[
                  t("sidebar_actions.report_bug"),
                  t("sidebar_actions.connection"),
                  t("sidebar_actions.approvals"),
                  t("sidebar_actions.questions"),
                  t("sidebar_actions.notifications")
                ].map((label, index) => (
                  <button
                    className="block w-full px-3 py-2 text-left hover:bg-surface-raised focus:bg-surface-raised"
                    key={label}
                    onClick={() => invokeHiddenAction(index)}
                    role="menuitem"
                    type="button"
                  >
                    {label}
                  </button>
                ))}
              </div>
            ) : null}
            <div {...{ inert: "" }} aria-hidden="true" className="hidden" data-testid="sidebar-overflow-action-delegates" ref={hiddenActionsRef}>
              {actions}
            </div>
          </div>
        ) : (
          <div
            className={
              mode === "compact-brand"
                ? "grid max-w-54 flex-1 auto-cols-fr grid-flow-col items-center [&>button]:w-full [&>div>button]:w-full"
                : "flex shrink-0 items-center gap-1"
            }
          >
            {goToTrigger}
            {actions}
            <button
              aria-label={t("nav:close_sidebar")}
              className="inline-flex h-11 w-11 items-center justify-center rounded text-gray-700 hover:bg-gray-100 hover:text-brand dark:text-gray-300 dark:hover:bg-gray-800 lg:hidden"
              onClick={onCloseDrawer}
              type="button"
            >
              <CloseIcon />
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

function PubliliusSyrusFooter({ quote }: { quote: { latin: string; english: string } }) {
  return (
    <footer className="hidden lg:block py-4 text-center text-xs text-gray-400">
      <a href={PUBLILIUS_SYRUS_WIKIPEDIA_URL} rel="noopener" target="_blank" title={quote.english}>
        {quote.latin}
      </a>
    </footer>
  )
}

function FlashBanner({ flash }: { flash?: BootstrapPayload["flash"] }) {
  const [visible, setVisible] = useState(Boolean(flash?.alert || flash?.notice))
  const message = flash?.alert || flash?.notice

  useEffect(() => {
    setVisible(Boolean(message))
  }, [message])

  if (!message) return null
  if (!flash?.alert && flash?.notice && visible) return <NoticeToast message={flash.notice} onDismiss={() => setVisible(false)} />
  if (!visible) return null

  const tone = flash?.alert ? "border-red-200 bg-red-50 text-red-700" : "border-green-200 bg-green-50 text-green-700"
  return (
    <div className="mx-auto max-w-[96rem] px-6 pt-4">
      <p className={`inline-block rounded border px-3 py-2 text-sm ${tone}`}>{message}</p>
    </div>
  )
}

function SystemAlertsBanner({ alerts, prefix }: { alerts?: BootstrapPayload["system_alerts"]; prefix: string }) {
  const { t } = useTranslation("nav")
  const [dismissed, setDismissed] = useState<Set<string>>(() => readDismissedSystemAlerts())
  const active = (alerts || []).filter((alert) => !dismissed.has(alert.dismissal_key))
  const [selectedId, setSelectedId] = useState<string | null>(null)
  const activeIndex = Math.max(
    0,
    active.findIndex((alert) => alert.id === selectedId)
  )
  const selected = active[activeIndex]
  // Remember the initial selection and any fallback across subsequent polls.
  const currentId = selected?.id ?? null
  useEffect(() => {
    setSelectedId(currentId)
  }, [currentId])

  if (!selected) return null

  function dismiss(alert: NonNullable<BootstrapPayload["system_alerts"]>[number]) {
    setDismissed((current) => {
      const next = new Set(current)
      next.add(alert.dismissal_key)
      writeDismissedSystemAlerts(next, alerts || [])
      return next
    })
  }

  return (
    <section aria-label={t("nav:system_alerts_aria")} className="mx-auto max-w-[96rem] space-y-2 px-6 pt-4">
      <CarouselControls
        activeIndex={activeIndex}
        count={active.length}
        labels={{
          position: (index, count) => t("nav:system_alert_position", { index, count }),
          previous: t("nav:system_alert_previous"),
          next: t("nav:system_alert_next")
        }}
        onSelect={(index) => setSelectedId(active[index].id)}
      />
      <SystemAlertItem alert={selected} key={selected.id} prefix={prefix} onDismiss={() => dismiss(selected)} />
    </section>
  )
}

function SystemAlertItem({
  alert,
  prefix,
  onDismiss
}: {
  alert: NonNullable<BootstrapPayload["system_alerts"]>[number]
  prefix: string
  onDismiss: () => void
}) {
  const { t } = useTranslation("nav")
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const [reauthorizingProvider, setReauthorizingProvider] = useState<ConnectableAgentProvider | null>(null)
  const action = useMutation<{ redirect_to?: string } | null, Error, Extract<SystemAlertAction, { path: string }>>({
    mutationFn: (payload: Extract<SystemAlertAction, { path: string }>) => postJson(payload.path, payload.params || {}),
    onSuccess: (payload) => {
      queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) =>
        current ? { ...current, system_alerts: current.system_alerts?.filter((candidate) => candidate.id !== alert.id) } : current
      )
      void queryClient.invalidateQueries({ queryKey: ["dashboard"] })
      void queryClient.invalidateQueries({ queryKey: ["chats"] })
      if (payload?.redirect_to) navigate(withRoutePrefix(payload.redirect_to, prefix))
    }
  })
  const tone =
    {
      alarm: "border-red-200 bg-red-50 text-red-900",
      warn: "border-amber-200 bg-amber-50 text-amber-900",
      info: "border-info/30 bg-info/10 text-info"
    }[alert.severity] || "border-gray-200 bg-gray-50 text-gray-900"

  return (
    <article className={`relative rounded border px-4 py-3 pr-14 text-sm wrap-anywhere ${tone}`}>
      <div className="absolute right-3 top-3" data-testid="system-alert-dismiss-container">
        <button
          aria-label={t("nav:system_alert_dismiss")}
          className="inline-flex h-8 w-8 shrink-0 items-center justify-center rounded border border-transparent hover:border-current hover:bg-white/60"
          onClick={onDismiss}
          type="button"
        >
          <CloseIcon className="h-4 w-4" />
        </button>
      </div>
      <div className="min-w-0 space-y-2" data-testid="system-alert-content">
        <h2 className="font-semibold">{alert.title}</h2>
        <p dangerouslySetInnerHTML={{ __html: alert.message }} />
        {alert.action_steps.length > 0 ? (
          <ul className="list-disc space-y-1 pl-5">
            {alert.action_steps.map((step) => (
              <li dangerouslySetInnerHTML={{ __html: step }} key={step} />
            ))}
          </ul>
        ) : null}
      </div>
      {alert.cta || alert.actions?.length ? (
        <div className="mt-3 flex flex-wrap items-center gap-2">
          {alert.cta ? (
            <Link
              className="max-w-full rounded border border-current px-3 py-1.5 text-center font-medium hover:bg-white/60"
              to={withRoutePrefix(alert.cta.path, prefix)}
            >
              {alert.cta.text}
            </Link>
          ) : null}
          {alert.actions?.map((alertAction) => (
            <button
              className={`inline-flex items-center justify-center rounded border border-current px-3 py-1.5 font-medium hover:bg-white/60 disabled:cursor-not-allowed disabled:opacity-60 ${alertAction.destructive ? "text-red-900" : ""}`}
              disabled={action.isPending}
              key={systemAlertActionKey(alertAction)}
              onClick={() => {
                if (isReauthorizeProviderAction(alertAction)) {
                  if (agentProviderHasConnectPanel(alertAction.provider)) {
                    setReauthorizingProvider(alertAction.provider)
                  }
                  return
                }
                action.mutate(alertAction)
              }}
              type="button"
            >
              {alertAction.text}
            </button>
          ))}
        </div>
      ) : null}
      {action.isError ? <p className="mt-2 text-xs font-medium">{t("nav:system_alert_action_failed")}</p> : null}
      {reauthorizingProvider ? (
        <ProviderReauthorizationModal
          onClose={() => setReauthorizingProvider(null)}
          onSaved={() => {
            setReauthorizingProvider(null)
            queryClient.setQueryData<BootstrapPayload>(["bootstrap"], (current) =>
              current ? { ...current, system_alerts: current.system_alerts?.filter((candidate) => candidate.id !== alert.id) } : current
            )
            void queryClient.invalidateQueries({ queryKey: ["me"] })
            void queryClient.invalidateQueries({ queryKey: ["dashboard"] })
            void queryClient.invalidateQueries({ queryKey: ["chats"] })
          }}
          provider={reauthorizingProvider}
          title={alert.title}
        />
      ) : null}
    </article>
  )
}

function isReauthorizeProviderAction(action: SystemAlertAction): action is Extract<SystemAlertAction, { kind: "reauthorize_provider" }> {
  return action.kind === "reauthorize_provider"
}

function systemAlertActionKey(action: SystemAlertAction) {
  if (isReauthorizeProviderAction(action)) return `${action.kind}:${action.provider}:${action.text}`

  return `${action.method}:${action.path}:${action.text}`
}

function ProviderReauthorizationModal({
  onClose,
  onSaved,
  provider,
  title
}: {
  onClose: () => void
  onSaved: () => void
  provider: ConnectableAgentProvider
  title: string
}) {
  const { t } = useT("settings")

  return (
    <Modal
      className="max-h-[calc(100vh-2rem)] w-full max-w-lg overflow-y-auto rounded-lg bg-white shadow-xl dark:bg-gray-900"
      labelledBy="provider-reauthorization-title"
      onClose={onClose}
      open
    >
      <div className="space-y-5 p-5 sm:p-6">
        <div className="flex items-start justify-between gap-4">
          <div>
            <h2 className="text-lg font-semibold text-gray-900 dark:text-gray-100" id="provider-reauthorization-title">
              {title}
            </h2>
            <p className="mt-1 text-sm text-gray-600 dark:text-gray-400">{t("configure_agent.description")}</p>
          </div>
          <button
            aria-label={t("configure_agent.close")}
            className="flex h-10 w-10 shrink-0 items-center justify-center rounded-lg text-gray-500 hover:bg-gray-100 hover:text-gray-700 focus:outline-none focus:ring-2 focus:ring-brand dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-300"
            onClick={onClose}
            type="button"
          >
            <CloseIcon className="h-7 w-7" />
          </button>
        </div>
        <AgentProviderConnectPanel autoFocus onCancel={onClose} onSaved={onSaved} provider={provider} />
      </div>
    </Modal>
  )
}

function readDismissedSystemAlerts(): Set<string> {
  try {
    const raw = window.localStorage.getItem(SYSTEM_ALERT_DISMISSALS_KEY)
    const values = raw ? JSON.parse(raw) : []
    return new Set(Array.isArray(values) ? values.filter((value): value is string => typeof value === "string") : [])
  } catch {
    return new Set()
  }
}

function writeDismissedSystemAlerts(dismissed: Set<string>, alerts: BootstrapPayload["system_alerts"]) {
  try {
    const liveKeys = new Set((alerts || []).map((alert) => alert.dismissal_key))
    const values = [...dismissed].filter((key) => liveKeys.has(key))
    window.localStorage.setItem(SYSTEM_ALERT_DISMISSALS_KEY, JSON.stringify(values))
  } catch {
    // localStorage can be unavailable in private or restricted browser contexts.
  }
}

function AdminNav({
  children,
  featureFlags,
  normalizedPath,
  prefix
}: {
  children: ReactNode
  featureFlags: Record<string, boolean>
  normalizedPath: string
  prefix: string
}) {
  const { t } = useTranslation(["admin", "nav"])
  const pluginPages = useQuery({
    queryKey: ["admin", "plugin_pages"],
    queryFn: fetchAdminPluginPages,
    staleTime: 5 * 60_000,
    refetchOnWindowFocus: false
  })
  const [searchQuery, setSearchQuery] = useState("")

  const adminNavItems = useMemo(() => buildAdminNavItems(featureFlags, pluginPages.data?.pages || [], t), [featureFlags, pluginPages.data, t])
  const { overviewItem, groups, ungroupedExtensions } = useMemo(() => filterAdminNavItems(adminNavItems, searchQuery), [adminNavItems, searchQuery])
  const searching = searchQuery.trim().length > 0
  const hasSearchResults = Boolean(overviewItem || groups.length > 0 || ungroupedExtensions.length > 0)

  return (
    <>
      {/* Desktop: sticky vertical sidebar */}
      <nav
        aria-label={t("nav:admin_nav_aria")}
        className="hidden lg:block sticky top-0 h-screen w-48 shrink-0 overflow-y-auto border-r border-gray-200 bg-white px-2 py-3 dark:border-gray-800 dark:bg-gray-950"
        title={t("nav:admin_title")}
      >
        <AdminNavSearch onChange={setSearchQuery} value={searchQuery} />
        {overviewItem && (
          <div className="mb-3">
            <AdminNavLink item={overviewItem} normalizedPath={normalizedPath} prefix={prefix} />
          </div>
        )}
        <div className="space-y-4">
          {groups.map(({ group, items }) => (
            <section key={group.id}>
              <p className="mb-1 px-2.5 text-xs font-semibold uppercase tracking-wider text-gray-500 dark:text-gray-400">{t(`admin:${group.labelKey}`)}</p>
              <div className="space-y-0.5">
                {items.map((item) => (
                  <AdminNavLink key={item.id} item={item} normalizedPath={normalizedPath} prefix={prefix} />
                ))}
              </div>
            </section>
          ))}
          {ungroupedExtensions.length > 0 && (
            <section>
              <div className="space-y-0.5">
                {ungroupedExtensions.map((item) => (
                  <AdminNavLink key={item.id} item={item} normalizedPath={normalizedPath} prefix={prefix} />
                ))}
              </div>
            </section>
          )}
          {searching && !hasSearchResults && <p className="px-2.5 text-sm text-gray-500 dark:text-gray-400">{t("nav:admin_nav_no_results")}</p>}
        </div>
      </nav>
      {/* Content area: mobile accordion above page content */}
      <div className="min-w-0 flex-1">
        <div className="border-b border-gray-200 bg-white dark:border-gray-800 dark:bg-gray-950 lg:hidden">
          <AdminNavAccordion
            groups={groups}
            normalizedPath={normalizedPath}
            overviewItem={overviewItem}
            prefix={prefix}
            searchQuery={searchQuery}
            setSearchQuery={setSearchQuery}
            ungroupedExtensions={ungroupedExtensions}
          />
        </div>
        {children}
      </div>
    </>
  )
}

function AdminNavSearch({ onChange, value }: { onChange: (value: string) => void; value: string }) {
  const { t } = useTranslation("nav")
  const inputId = `${useId()}-admin-nav-search`

  return (
    <div className="mb-3 px-1">
      <label className="sr-only" htmlFor={inputId}>
        {t("admin_nav_search_label")}
      </label>
      <div className="relative">
        <SearchIcon />
        <Input
          className="h-9 pl-8 text-sm"
          id={inputId}
          onChange={(event) => onChange(event.target.value)}
          placeholder={t("admin_nav_search_placeholder")}
          type="search"
          value={value}
        />
      </div>
    </div>
  )
}

function AdminNavLink({ item, normalizedPath, prefix }: { item: MergedAdminNavItem; normalizedPath: string; prefix: string }) {
  const active = item.paths.some((p) => adminNavItemActive(normalizedPath, p))
  return (
    <Link className={adminNavLinkClass(active)} to={withRoutePrefix(item.to, prefix)}>
      {item.label}
    </Link>
  )
}

function AdminNavAccordion({
  groups,
  normalizedPath,
  overviewItem,
  prefix,
  searchQuery,
  setSearchQuery,
  ungroupedExtensions
}: {
  groups: Array<{ group: AdminNavGroup; items: MergedAdminNavItem[] }>
  normalizedPath: string
  overviewItem: MergedAdminNavItem | undefined
  prefix: string
  searchQuery: string
  setSearchQuery: (value: string) => void
  ungroupedExtensions: MergedAdminNavItem[]
}) {
  const { t } = useTranslation(["admin", "nav"])
  const searching = searchQuery.trim().length > 0
  const hasSearchResults = Boolean(overviewItem || groups.length > 0 || ungroupedExtensions.length > 0)
  const activeGroupId = useMemo(
    () => groups.find(({ items }) => items.some((item) => item.paths.some((p) => adminNavItemActive(normalizedPath, p))))?.group.id ?? null,
    [groups, normalizedPath]
  )
  const [expandedId, setExpandedId] = useState<string | null>(activeGroupId)

  useEffect(() => {
    if (searching) return
    setExpandedId(activeGroupId)
  }, [activeGroupId, searching])

  return (
    <div>
      <div className="px-4 pt-2">
        <AdminNavSearch onChange={setSearchQuery} value={searchQuery} />
      </div>
      {overviewItem && (
        <div className="px-4 py-2">
          <AdminNavLink item={overviewItem} normalizedPath={normalizedPath} prefix={prefix} />
        </div>
      )}
      {groups.map(({ group, items }) => {
        const isExpanded = searching || expandedId === group.id
        const hasActive = items.some((item) => item.paths.some((p) => adminNavItemActive(normalizedPath, p)))
        return (
          <div className="border-t border-gray-100 dark:border-gray-800" key={group.id}>
            <button
              aria-expanded={isExpanded}
              className={`flex w-full items-center justify-between px-4 py-2 text-sm font-medium hover:bg-gray-50 dark:hover:bg-gray-900 ${hasActive ? "text-brand" : "text-gray-700 dark:text-gray-300"}`}
              onClick={() => setExpandedId(isExpanded ? null : group.id)}
              type="button"
            >
              <span>{t(`admin:${group.labelKey}`)}</span>
              <ChevronDownIcon className={`h-4 w-4 transition-transform ${isExpanded ? "rotate-180" : ""}`} />
            </button>
            {isExpanded && (
              <div className="space-y-0.5 px-4 pb-2">
                {items.map((item) => (
                  <AdminNavLink key={item.id} item={item} normalizedPath={normalizedPath} prefix={prefix} />
                ))}
              </div>
            )}
          </div>
        )
      })}
      {ungroupedExtensions.length > 0 && (
        <div className="space-y-0.5 border-t border-gray-100 px-4 pb-2 pt-1 dark:border-gray-800">
          {ungroupedExtensions.map((item) => (
            <AdminNavLink key={item.id} item={item} normalizedPath={normalizedPath} prefix={prefix} />
          ))}
        </div>
      )}
      {searching && !hasSearchResults && (
        <p className="border-t border-gray-100 px-4 py-3 text-sm text-gray-500 dark:border-gray-800 dark:text-gray-400">{t("nav:admin_nav_no_results")}</p>
      )}
    </div>
  )
}

const NAV_ITEM_WRAPPER_BASE = "group relative -ml-4 cursor-grab rounded pl-4 active:cursor-grabbing"

function navItemWrapperClass(collapsed: boolean, dragging: boolean, editMode: boolean) {
  if (collapsed) return ""
  return [NAV_ITEM_WRAPPER_BASE, dragging ? "opacity-50" : "", editMode ? "syrus-nav-wiggle flex items-center" : ""].filter(Boolean).join(" ")
}

function SidebarEditToggleButton({ ariaLabel, label, onClick }: { ariaLabel: string; label: string; onClick: () => void }) {
  return (
    <button
      aria-label={ariaLabel}
      className="ml-1 shrink-0 rounded px-1.5 py-0.5 text-xs text-text-secondary hover:bg-surface-raised hover:text-brand"
      onClick={onClick}
      type="button"
    >
      {label}
    </button>
  )
}

function SidebarContent({
  collapsed,
  goToTrigger,
  dashboardSubnavEnabled,
  featureFlags,
  hiddenNavIds,
  hiddenNavItems,
  navItems,
  onCloseDrawer,
  onNotice,
  onOpenBugReport,
  onReorderNavItems,
  onSetNavHidden,
  onStartChat,
  onStartGroupChat,
  prefix,
  mobileDrawer = false,
  searchShortcutsEnabled = true,
  showTeamProfile,
  startingChat,
  user,
  unreadNotificationsCount,
  onHoverStart,
  onHoverEnd
}: {
  collapsed: boolean
  goToTrigger?: ReactNode
  dashboardSubnavEnabled: boolean
  featureFlags: Record<string, boolean>
  hiddenNavIds: string[]
  hiddenNavItems: SidebarNavItem[]
  navItems: SidebarNavItem[]
  onCloseDrawer: () => void
  onNotice: (message: string | null) => void
  onOpenBugReport: () => void
  onReorderNavItems: (order: string[]) => void
  onSetNavHidden: (hidden: string[]) => void
  onStartChat: (repositoryId?: number | null) => void
  onStartGroupChat: () => void
  prefix: string
  mobileDrawer?: boolean
  searchShortcutsEnabled?: boolean
  showTeamProfile: boolean
  startingChat: boolean
  user: BootstrapPayload["current_user"] | undefined
  unreadNotificationsCount: number
  onHoverStart?: () => void
  onHoverEnd?: () => void
}) {
  const { t } = useTranslation("nav")
  const subnavEnabled = dashboardSubnavEnabled && !collapsed
  const activeSubnavItem = navItems.find((item) => item.active && itemHasSubnav(item, subnavEnabled))
  const [openSubnavItemId, setOpenSubnavItemId] = useState<string | null>(activeSubnavItem?.id ?? null)
  // "setup" (onboarding-only) is excluded from drag reordering; only the
  // plugin-extensible primary nav below it is reorderable.
  const setupItem = navItems.find((item) => item.id === "setup")
  const reorderableNavItems = useMemo(() => navItems.filter((item) => item.id !== "setup"), [navItems])
  const [orderedNavItems, setOrderedNavItems] = useState(reorderableNavItems)
  const orderedNavItemsRef = useRef(reorderableNavItems)
  const navDragIndexRef = useRef<number | null>(null)
  const [draggingNavItemId, setDraggingNavItemId] = useState<string | null>(null)
  const [editingNav, setEditingNav] = useState(false)
  // Edit mode needs the full-width layout; it's unavailable on the collapsed rail
  // (the hover-peek overlay and mobile drawer render expanded and can edit).
  const editMode = editingNav && !collapsed

  useEffect(() => {
    if (activeSubnavItem) setOpenSubnavItemId(activeSubnavItem.id)
  }, [activeSubnavItem?.id])

  useEffect(() => {
    // Skip while a drag is in progress: resyncing here would snap the live
    // reorder back to the server order out from under the user's gesture,
    // and leave navDragIndexRef pointing at a now-stale index.
    if (navDragIndexRef.current != null) return
    setOrderedNavItems(reorderableNavItems)
    orderedNavItemsRef.current = reorderableNavItems
  }, [reorderableNavItems])

  function handlePrimaryNavClick(item: SidebarNavItem, event: MouseEvent<HTMLAnchorElement>) {
    if (itemHasSubnav(item, subnavEnabled)) {
      if (item.active) {
        event.preventDefault()
        setOpenSubnavItemId((current) => (current === item.id ? null : item.id))
        return
      }

      setOpenSubnavItemId(item.id)
      onCloseDrawer()
      return
    }

    setOpenSubnavItemId(null)
    onCloseDrawer()
  }

  // Reuses the same native HTML5 DnD pattern as RecentChatsSidebar's chat
  // reordering rather than adding a drag-and-drop dependency. Tradeoff: like
  // that existing pattern, this is mouse/touch-driven only — there's no
  // keyboard-accessible way to reorder items yet.
  function startNavItemDrag(index: number, event: DragEvent<HTMLElement>) {
    navDragIndexRef.current = index
    setDraggingNavItemId(orderedNavItemsRef.current[index]?.id ?? null)
    event.dataTransfer.effectAllowed = "move"
  }

  function dragOverNavItem(index: number, event: DragEvent<HTMLElement>) {
    const sourceIndex = navDragIndexRef.current
    if (sourceIndex == null) return

    event.preventDefault()
    event.dataTransfer.dropEffect = "move"
    if (sourceIndex === index) return

    const next = [...orderedNavItemsRef.current]
    const [moved] = next.splice(sourceIndex, 1)
    next.splice(index, 0, moved)
    orderedNavItemsRef.current = next
    navDragIndexRef.current = index
    setOrderedNavItems(next)
  }

  function dropNavItem(event: DragEvent<HTMLElement>) {
    if (navDragIndexRef.current == null) return

    event.preventDefault()
    const reordered = orderedNavItemsRef.current
    const changed = reordered.some((item, index) => reorderableNavItems[index]?.id !== item.id)
    endNavItemDrag({ resetOrder: false })
    if (changed) onReorderNavItems(reordered.map((item) => item.id))
  }

  function endNavItemDrag({ resetOrder = true }: { resetOrder?: boolean } = {}) {
    const wasDragging = navDragIndexRef.current != null
    navDragIndexRef.current = null
    setDraggingNavItemId(null)
    if (!wasDragging || !resetOrder) return

    orderedNavItemsRef.current = reorderableNavItems
    setOrderedNavItems(reorderableNavItems)
  }

  function hideNavItem(id: string) {
    onSetNavHidden([...hiddenNavIds.filter((hiddenId) => hiddenId !== id), id])
  }

  function showNavItem(id: string) {
    onSetNavHidden(hiddenNavIds.filter((hiddenId) => hiddenId !== id))
  }

  const secondaryActions = (
    <>
      {showTeamProfile ? (
        <Button
          aria-label={collapsed ? t("nav:new_group_chat") : undefined}
          className={collapsed ? "h-9 w-9 px-0" : "w-full"}
          disabled={!user}
          onClick={onStartGroupChat}
          size={collapsed ? "icon" : "sm"}
          title={collapsed ? t("nav:new_group_chat") : undefined}
          variant="secondary"
        >
          <TeamIcon />
          {collapsed ? null : <span>{t("nav:new_group_chat")}</span>}
        </Button>
      ) : null}
      {collapsed ? goToTrigger : null}
      <SidebarSearchForm
        mobileDrawer={mobileDrawer}
        collapsed={collapsed}
        onCloseDrawer={onCloseDrawer}
        prefix={prefix}
        searchShortcutsEnabled={searchShortcutsEnabled}
      />
      {collapsed ? null : <SidebarMaintenanceTasks admin={Boolean(user?.admin)} prefix={prefix} />}
    </>
  )

  return (
    <div
      className={`flex h-full min-h-0 w-full flex-col border-r border-gray-200 bg-white dark:border-gray-800 dark:bg-gray-950 ${
        mobileDrawer ? "pt-[env(safe-area-inset-top)]" : ""
      }`}
      data-testid={collapsed ? "sidebar-rail" : "sidebar-content"}
      onMouseEnter={onHoverStart}
      onMouseLeave={onHoverEnd}
    >
      <SidebarHeader
        collapsed={collapsed}
        goToTrigger={collapsed ? null : goToTrigger}
        mobileDrawer={mobileDrawer}
        onCloseDrawer={onCloseDrawer}
        onOpenBugReport={onOpenBugReport}
        prefix={prefix}
        unreadNotificationsCount={unreadNotificationsCount}
        user={user}
      />
      {mobileDrawer ? (
        <div className="z-20 shrink-0 bg-white px-3 py-3 shadow-sm dark:bg-gray-950" data-sidebar-pinned-actions="new-chat">
          <NewChatLauncher collapsed={collapsed} disabled={!user || startingChat} onStartChat={onStartChat} />
        </div>
      ) : null}
      <div
        className={`min-h-0 flex-1 overflow-y-auto ${mobileDrawer ? "overscroll-contain" : ""}`}
        data-mobile-drawer-scroll-region={mobileDrawer ? "true" : undefined}
      >
        {mobileDrawer ? (
          <div className="space-y-3 px-3 pt-3">{secondaryActions}</div>
        ) : (
          <div className={`sticky top-0 z-20 space-y-3 bg-white py-4 dark:bg-gray-950 ${collapsed ? "flex flex-col items-center px-0" : "px-3"}`}>
            <NewChatLauncher collapsed={collapsed} disabled={!user || startingChat} onStartChat={onStartChat} />
            {secondaryActions}
          </div>
        )}
        <div className={`${collapsed ? "px-0" : "px-3"} pb-4`}>
          <nav aria-label={t("nav:primary_nav_aria")} className={`flex flex-col gap-1 text-sm ${collapsed ? "items-center" : ""}`}>
            {setupItem ? (
              <Link
                className={sidebarLinkClass(setupItem.active, collapsed)}
                key={setupItem.id}
                onClick={(event) => handlePrimaryNavClick(setupItem, event)}
                title={collapsed ? setupItem.label : undefined}
                to={setupItem.to}
              >
                {setupItem.icon}
                <span className={collapsed ? "sr-only" : ""}>{setupItem.label}</span>
              </Link>
            ) : null}
            {orderedNavItems.map((item, index) => (
              // The drag handle/grip wrapper stays scoped to just the link row (not
              // SidebarDashboardNav below it) so an expanded Dashboard subnav doesn't
              // grow the `relative` positioning context the grip icon centers within,
              // and isn't itself part of the draggable surface.
              <div key={item.id}>
                <div
                  className={navItemWrapperClass(collapsed, draggingNavItemId === item.id, editMode)}
                  data-testid={editMode ? `sidebar-edit-item-${item.id}` : undefined}
                  draggable={!collapsed}
                  onDragEnd={collapsed ? undefined : () => endNavItemDrag()}
                  onDragOver={collapsed ? undefined : (event) => dragOverNavItem(index, event)}
                  onDragStart={collapsed ? undefined : (event) => startNavItemDrag(index, event)}
                  onDrop={collapsed ? undefined : dropNavItem}
                >
                  <Link
                    className={`${sidebarLinkClass(item.active, collapsed)} ${editMode ? "min-w-0 flex-1" : ""}`}
                    onClick={(event) => handlePrimaryNavClick(item, event)}
                    title={collapsed ? item.label : undefined}
                    to={item.to}
                  >
                    {item.icon}
                    <span className={collapsed ? "sr-only" : ""}>{item.label}</span>
                    {!collapsed && item.badge ? (
                      <AttentionBadge className="ml-auto rounded-full px-1.5 py-0.5 text-xs leading-none">{item.badge}</AttentionBadge>
                    ) : null}
                  </Link>
                  {collapsed ? null : <GripIcon />}
                  {editMode && item.id !== "dashboard" ? (
                    <SidebarEditToggleButton
                      ariaLabel={t("nav:sidebar_hide_item", { item: item.label })}
                      label={t("nav:sidebar_hide")}
                      onClick={() => hideNavItem(item.id)}
                    />
                  ) : null}
                </div>
                {item.id === "dashboard" && subnavEnabled && !editMode ? (
                  <SidebarDashboardNav expanded={openSubnavItemId === item.id} onCloseDrawer={onCloseDrawer} prefix={prefix} />
                ) : subnavEnabled && !editMode && item.smartFolderApiPath && item.smartFolderSubject ? (
                  <SidebarPluginSmartFolderNav expanded={openSubnavItemId === item.id} item={item} prefix={prefix} />
                ) : null}
              </div>
            ))}
            {editMode ? (
              <section aria-labelledby="sidebar-hidden-heading" className="mt-3" data-testid="sidebar-hidden-list">
                <h3 className="px-1 pb-1 text-xs font-semibold uppercase text-gray-500 dark:text-gray-400" id="sidebar-hidden-heading">
                  {t("nav:sidebar_hidden_heading")}
                </h3>
                {hiddenNavItems.length === 0 ? (
                  <p className="px-1 text-xs text-gray-500 dark:text-gray-400">{t("nav:sidebar_hidden_empty")}</p>
                ) : (
                  <ul className="flex flex-col gap-1">
                    {hiddenNavItems.map((item) => (
                      <li className="syrus-nav-wiggle flex items-center opacity-70" key={item.id}>
                        <span className={`${sidebarLinkClass(false, false)} min-w-0 flex-1`}>
                          {item.icon}
                          <span>{item.label}</span>
                        </span>
                        <SidebarEditToggleButton
                          ariaLabel={t("nav:sidebar_show_item", { item: item.label })}
                          label={t("nav:sidebar_show")}
                          onClick={() => showNavItem(item.id)}
                        />
                      </li>
                    ))}
                  </ul>
                )}
              </section>
            ) : null}
          </nav>
          {editMode ? (
            <div className="mt-2 flex justify-end">
              <button
                className="rounded px-2 py-1 text-xs font-medium text-brand hover:bg-gray-100 dark:hover:bg-gray-800"
                onClick={() => setEditingNav(false)}
                type="button"
              >
                {t("nav:sidebar_edit_done")}
              </button>
            </div>
          ) : null}
          {editMode ? (
            <style>{`@keyframes syrus-nav-wiggle{0%,100%{transform:rotate(-0.6deg)}50%{transform:rotate(0.6deg)}}.syrus-nav-wiggle{animation:syrus-nav-wiggle .35s ease-in-out infinite}@media (prefers-reduced-motion: reduce){.syrus-nav-wiggle{animation:none}}`}</style>
          ) : null}
        </div>
        {collapsed ? null : (
          <RecentChatsSidebar
            featureFlags={featureFlags}
            onCloseDrawer={onCloseDrawer}
            onNotice={onNotice}
            onStartChat={onStartChat}
            prefix={prefix}
            startingChat={startingChat}
            userPresent={Boolean(user)}
          />
        )}
        {mobileDrawer && !collapsed ? <ShellNotices /> : null}
      </div>
      {collapsed || mobileDrawer ? null : <ShellNotices />}
      <div
        className={`shrink-0 border-t border-gray-200 dark:border-gray-800 ${collapsed ? "p-2" : "p-3"} ${
          mobileDrawer ? "pb-[calc(0.75rem+env(safe-area-inset-bottom))]" : ""
        }`}
        data-sidebar-account-footer="true"
      >
        {user ? (
          <nav aria-label={t("account_aria")}>
            <SettingsPopup
              collapsed={collapsed}
              onCloseDrawer={onCloseDrawer}
              onCustomizeSidebar={() => setEditingNav(true)}
              onNotice={onNotice}
              prefix={prefix}
              showTeamProfile={showTeamProfile}
              user={user}
            />
          </nav>
        ) : null}
      </div>
    </div>
  )
}

type SidebarNavItem = {
  id: string
  label: string
  to: string
  rawTo: string
  active: boolean
  icon: ReactNode
  badge?: number
  smartFolderApiPath?: string | null
  smartFolderSubject?: string | null
  smartFolderAllLink?: boolean
}

export function NewChatLauncher({
  collapsed,
  disabled,
  onStartChat
}: {
  collapsed: boolean
  disabled: boolean
  onStartChat: (repositoryId?: number | null) => void
}) {
  const { t } = useTranslation("nav")

  if (collapsed) {
    return (
      <Button aria-label={t("nav:new_chat")} className="h-9 w-9 px-0" disabled={disabled} onClick={() => onStartChat()} size="icon" title={t("nav:new_chat")}>
        <PlusIcon />
      </Button>
    )
  }

  return (
    <div className="space-y-1">
      <Button className="w-full" disabled={disabled} onClick={() => onStartChat()}>
        <PlusIcon />
        <span>{t("nav:new_chat")}</span>
      </Button>
    </div>
  )
}

function itemHasSubnav(item: SidebarNavItem, dashboardSubnavEnabled = true) {
  return dashboardSubnavEnabled && (item.id === "dashboard" || Boolean(item.smartFolderApiPath && item.smartFolderSubject))
}

function isCoarsePointer() {
  return typeof window !== "undefined" && typeof window.matchMedia === "function" && window.matchMedia("(pointer: coarse)").matches
}

function SidebarSearchForm({
  mobileDrawer,
  collapsed,
  onCloseDrawer,
  prefix,
  searchShortcutsEnabled
}: {
  collapsed: boolean
  onCloseDrawer: () => void
  prefix: string
  mobileDrawer?: boolean
  searchShortcutsEnabled: boolean
}) {
  const location = useLocation()
  const navigate = useNavigate()
  const { t } = useTranslation("nav")
  const searchId = useId()
  const inputRef = useRef<HTMLInputElement | null>(null)
  const [query, setQuery] = useState(() => searchQueryFromLocation(location.search, location.pathname))
  const userEditedRef = useRef(false)

  function submitSearch(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    navigateToSearch(query)
  }

  function navigateToSearch(value: string) {
    const trimmedQuery = value.trim()
    onCloseDrawer()
    navigate(trimmedQuery ? `${prefix}/search?query=${encodeURIComponent(trimmedQuery)}` : `${prefix}/search`)
  }

  useEffect(() => {
    userEditedRef.current = false
    setQuery(searchQueryFromLocation(location.search, location.pathname))
  }, [location.search, location.pathname])

  useEffect(() => {
    if (!searchShortcutsEnabled || !userEditedRef.current || isCoarsePointer()) return

    const timer = window.setTimeout(() => {
      navigateToSearch(query)
    }, 300)

    return () => window.clearTimeout(timer)
  }, [query, searchShortcutsEnabled])

  useEffect(() => {
    if (!searchShortcutsEnabled) return

    function focusSearch(event: globalThis.KeyboardEvent) {
      const target = event.target
      const targetElement = target instanceof HTMLElement ? target : null
      const typingTarget = targetElement?.tagName === "INPUT" || targetElement?.tagName === "TEXTAREA" || targetElement?.isContentEditable
      const shortcut = event.key === "/" || ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k")
      if (!shortcut || typingTarget) return

      event.preventDefault()
      inputRef.current?.focus()
      inputRef.current?.select()
    }

    window.addEventListener("keydown", focusSearch)
    return () => window.removeEventListener("keydown", focusSearch)
  }, [searchShortcutsEnabled])

  if (collapsed) {
    return (
      <button
        aria-label={t("nav:search_label")}
        className="relative mx-auto flex h-9 w-9 items-center justify-center rounded-[var(--radius-control)] border-[length:var(--border-width)] border-border bg-surface text-text-muted hover:bg-surface-raised hover:text-brand dark:hover:text-brand-emphasis"
        onClick={() => {
          onCloseDrawer()
          navigate(`${prefix}/search`)
        }}
        title={t("nav:search_label")}
        type="button"
      >
        <SearchIcon />
      </button>
    )
  }

  return (
    <form className="relative" onSubmit={submitSearch} role="search">
      <label className="sr-only" htmlFor={searchId}>
        {t("nav:search_label")}
      </label>
      <SearchIcon />
      <Input
        className="h-9 pl-9"
        id={searchId}
        data-workspace-search={mobileDrawer ? "mobile" : "desktop"}
        onChange={(event) => {
          userEditedRef.current = true
          setQuery(event.target.value)
        }}
        placeholder={t("nav:search_placeholder")}
        ref={inputRef}
        type="search"
        value={query}
      />
    </form>
  )
}

function SidebarMaintenanceTasks({ prefix, admin }: { prefix: string; admin: boolean }) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const [collapsed, setCollapsed] = useState(() => readMaintenanceSidebarState().collapsed)
  const [docsTask, setDocsTask] = useState<MaintenanceTask | null>(null)
  const [docsLoadingTaskId, setDocsLoadingTaskId] = useState<number | null>(null)
  const [docsError, setDocsError] = useState<unknown>(null)
  const tasks = useQuery({
    queryKey: ["maintenance_tasks", "sidebar"],
    queryFn: ({ signal }) => fetchMaintenanceSidebar(signal),
    staleTime: 0,
    refetchInterval: 15_000,
    // The chrome renders on the sign-in page too, where this endpoint 401s.
    // Every sibling query here is gated the same way.
    enabled: admin
  })
  const action = useMutation({
    mutationFn: ({ task, name }: { task: MaintenanceTask; name: "start" | "pause" | "resume" | "cancel" | "dismiss" }) =>
      runMaintenanceTaskAction(task.id, name),
    onSettled: async () => {
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ["maintenance_tasks", "sidebar"] }),
        queryClient.invalidateQueries({ queryKey: ["admin", "maintenance_tasks"] })
      ])
    }
  })
  const visibleTasks = tasks.data?.tasks ?? []
  const visibleTaskKeys = useMemo(() => visibleTasks.map(maintenanceSidebarTaskKey), [visibleTasks])

  useEffect(() => {
    if (!tasks.isSuccess) return

    const storedState = readMaintenanceSidebarState()
    const storedTaskKeys = new Set(storedState.taskKeys)
    const hasNewTask = storedState.hasTaskSnapshot && visibleTaskKeys.some((key) => !storedTaskKeys.has(key))
    const nextCollapsed = hasNewTask ? false : collapsed

    if (nextCollapsed !== collapsed) setCollapsed(nextCollapsed)
    writeMaintenanceSidebarState({ collapsed: nextCollapsed, taskKeys: visibleTaskKeys })
  }, [collapsed, tasks.isSuccess, visibleTaskKeys])

  function setCollapsedAndStore(nextCollapsed: boolean) {
    setCollapsed(nextCollapsed)
    writeMaintenanceSidebarState({ collapsed: nextCollapsed, taskKeys: visibleTaskKeys })
  }

  if (visibleTasks.length === 0) return null

  async function openDocs(task: MaintenanceTask) {
    setDocsLoadingTaskId(task.id)
    setDocsError(null)
    try {
      const fullTask = await queryClient.fetchQuery({
        queryKey: ["admin", "maintenance_tasks", String(task.id)],
        queryFn: ({ signal }) => fetchAdminMaintenanceTask(task.id, "?include_documentation=1", signal),
        staleTime: 0
      })
      setDocsTask(fullTask)
    } catch (error) {
      setDocsError(error)
    } finally {
      setDocsLoadingTaskId(null)
    }
  }

  return (
    <section aria-label={t("maintenance_tasks.sidebar_aria")}>
      <Surface className="space-y-2" padding="sm" variant="subtle">
        {action.isError ? <MutationError error={action.error} fallback={t("maintenance_tasks.error_action")} /> : null}
        {docsError ? <MutationError error={docsError} fallback={t("maintenance_tasks.detail_error_load")} /> : null}
        <div className="mb-2 flex items-center justify-between gap-2">
          <button
            aria-expanded={!collapsed}
            className="inline-flex min-w-0 items-center gap-1 text-xs font-semibold uppercase tracking-wide text-text-muted hover:text-text-primary"
            onClick={() => setCollapsedAndStore(!collapsed)}
            type="button"
          >
            <ChevronDownIcon className={`h-3.5 w-3.5 transition-transform ${collapsed ? "-rotate-90" : ""}`} />
            <span>{t("maintenance_tasks.sidebar_heading")}</span>
          </button>
          <LinkText className="text-xs" to={withRoutePrefix("/admin/maintenance_tasks", prefix)}>
            {t("maintenance_tasks.sidebar_all")}
          </LinkText>
        </div>
        {collapsed ? (
          <button className={MAINTENANCE_COLLAPSED_TRIGGER_CLASS} onClick={() => setCollapsedAndStore(false)} type="button">
            <span>{t("maintenance_tasks.sidebar_count", { count: visibleTasks.length })}</span>
            <span className="rounded-full bg-surface-raised px-1.5 py-0.5 text-[10px] font-semibold text-text-muted">{visibleTasks.length}</span>
          </button>
        ) : (
          <div className="space-y-1.5">
            {visibleTasks.map((task) => (
              <Surface className="space-y-1.5" key={task.id} padding="sm" variant="raised">
                <LinkText className="block truncate text-xs font-semibold" title={task.title} to={withRoutePrefix(task.paths.admin, prefix)}>
                  {task.title}
                </LinkText>
                {task.state === "running" && task.current_step_title ? <p className="truncate text-xs text-text-muted">{task.current_step_title}</p> : null}
                <TaskProgress task={task} />
                <div className="flex items-center justify-between gap-2">
                  <span className="truncate text-[11px] capitalize text-text-muted">{task.recurrence.replace(/_/g, " ")}</span>
                  <TaskActions
                    busy={action.isPending || docsLoadingTaskId === task.id}
                    compact
                    task={task}
                    onAction={(name) => action.mutate({ task, name })}
                    onDocs={() => void openDocs(task)}
                  />
                </div>
              </Surface>
            ))}
          </div>
        )}
        {docsTask ? <TaskDocumentationModal task={docsTask} onClose={() => setDocsTask(null)} /> : null}
      </Surface>
    </section>
  )
}

function searchQueryFromLocation(search: string, pathname: string) {
  if (!pathname.includes("/search")) return ""
  const params = new URLSearchParams(search)
  return params.get("query") || legacySearchQuery(params.get("q") || "")
}

function legacySearchQuery(value: string) {
  if (!value) return ""

  try {
    const padded = value.padEnd(value.length + ((4 - (value.length % 4)) % 4), "=")
    const json = window.atob(padded.replace(/-/g, "+").replace(/_/g, "/"))
    const parsed = JSON.parse(json)
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? "" : value
  } catch {
    return value
  }
}

function SidebarDashboardNav({ expanded, onCloseDrawer, prefix }: { expanded: boolean; onCloseDrawer: () => void; prefix: string }) {
  const location = useLocation()
  const queryClient = useQueryClient()
  const isDashboard = location.pathname.includes("/dashboard")
  const rowsSearch = dashboardApiSearch(location.pathname, location.search)
  const rowsQueryKey = useMemo(() => ["dashboard", "rows", rowsSearch] as const, [rowsSearch])
  const search = dashboardChromeSearch(location.pathname, location.search)
  const subject = dashboardSubjectFromPath(location.pathname) ?? "epic"
  const [renderedPayload, setRenderedPayload] = useState<DashboardChromePayload | null>(null)
  const [rowsPayload, setRowsPayload] = useState<DashboardRowsPayload | undefined>(() => queryClient.getQueryData<DashboardRowsPayload>(rowsQueryKey))
  const dashboard = useQuery({
    queryKey: ["dashboard", "chrome", search],
    queryFn: ({ signal }) => fetchDashboardChrome(search, { signal }),
    enabled: isDashboard,
    placeholderData: (previousData) => previousData
  })
  const controls = useQuery({
    queryKey: ["dashboard", "controls", subject],
    queryFn: ({ signal }) => fetchDashboardControls(subject, { signal }),
    enabled: isDashboard,
    staleTime: 60 * 60 * 1000
  })

  useEffect(() => {
    if (dashboard.data) setRenderedPayload(dashboard.data)
  }, [dashboard.data])

  useEffect(() => {
    setRowsPayload(queryClient.getQueryData<DashboardRowsPayload>(rowsQueryKey))

    return queryClient.getQueryCache().subscribe((event) => {
      if (event.query.queryKey[0] !== rowsQueryKey[0] || event.query.queryKey[1] !== rowsQueryKey[1] || event.query.queryKey[2] !== rowsQueryKey[2]) return

      setRowsPayload(queryClient.getQueryData<DashboardRowsPayload>(rowsQueryKey))
    })
  }, [queryClient, rowsQueryKey])

  const payload = dashboard.data ?? renderedPayload
  if (!payload) return null

  const smartFolderPayload =
    rowsPayload && controls.data
      ? mergeDashboardPayload(payload, rowsPayload, controls.data, { rowsCurrentForSearch: true })
      : { ...payload, rows_current_for_search: false }
  const inertAttributes = expanded ? {} : { inert: "" }

  return (
    <div
      {...inertAttributes}
      aria-hidden={!expanded}
      className={`grid overflow-hidden transition-[grid-template-rows,margin-top] duration-200 ease-out ${expanded ? "grid-rows-[1fr] mt-1" : "grid-rows-[0fr]"}`}
    >
      <div className={`min-h-0 overflow-hidden transition-opacity duration-150 ease-out ${expanded ? "opacity-100 delay-75" : "opacity-0"}`}>
        <div className="space-y-3 pl-7 pt-1">
          <SidebarDashboardSubjects onCloseDrawer={onCloseDrawer} payload={payload} prefix={prefix} />
          <DashboardSmartFolderNav payload={smartFolderPayload} prefix={prefix} search={location.search} />
        </div>
      </div>
    </div>
  )
}

function SidebarPluginSmartFolderNav({ expanded, item, prefix }: { expanded: boolean; item: SidebarNavItem; prefix: string }) {
  const { t } = useTranslation("nav")
  const location = useLocation()
  const queryClient = useQueryClient()
  const normalizedPath = location.pathname.replace(/^\/app-shell/, "") || "/"
  const smartFoldersActive = item.active && normalizedPath === item.rawTo
  const search = location.search
  const payload = useQuery({
    queryKey: sidebarFolderQueryKey(item.id, search),
    queryFn: () => fetchSmartFolderNavigation(item.smartFolderApiPath!, search),
    enabled: smartFoldersActive,
    placeholderData: (previousData) => previousData
  })
  const inertAttributes = expanded ? {} : { inert: "" }

  if (!payload.data?.smart_folders || payload.isError) return null

  return (
    <div
      {...inertAttributes}
      aria-hidden={!expanded}
      className={`grid overflow-hidden transition-[grid-template-rows,margin-top] duration-200 ease-out ${expanded ? "grid-rows-[1fr] mt-1" : "grid-rows-[0fr]"}`}
    >
      <div className={`min-h-0 overflow-hidden transition-opacity duration-150 ease-out ${expanded ? "opacity-100 delay-75" : "opacity-0"}`}>
        <div className="space-y-3 pl-7 pt-1">
          <AdminSmartFolderNav
            activeFolderId={payload.data.active_smart_folder_id}
            {...(item.smartFolderAllLink === false
              ? {}
              : {
                  allLabel: t("nav:sidebar_smart_folders_all", { label: item.label.toLowerCase() }),
                  allPath: item.rawTo
                })}
            allowSaveWithoutActiveFolder
            ariaLabel={t("nav:sidebar_smart_folders_aria", { label: item.label })}
            currentFilter={payload.data.filter}
            folders={payload.data.smart_folders}
            heading={t("nav:sidebar_smart_folders_heading")}
            onMutationSuccess={() => {
              void queryClient.invalidateQueries({ queryKey: ["sidebar", "smart_folders", item.id] })
            }}
            prefix={prefix}
            queryKey={["sidebar", "smart_folders", item.id]}
            savedHeading={payload.data.saved_folder_heading}
            subjectType={item.smartFolderSubject || undefined}
          />
        </div>
      </div>
    </div>
  )
}

function SidebarDashboardSubjects({ onCloseDrawer, payload, prefix }: { onCloseDrawer: () => void; payload: DashboardChromePayload; prefix: string }) {
  const { t } = useTranslation(["epics", "jobs", "common"])
  const location = useLocation()
  const activeSubject = dashboardSubjectFromPath(location.pathname) ?? payload.subject
  const subjects: Array<{ key: DashboardSubject; label: string; path: string }> = [
    { key: "epic", label: t("epics:title"), path: "/dashboard/epics" },
    { key: "job", label: t("jobs:title"), path: "/dashboard/jobs" },
    { key: "workflow", label: t("common:workflows"), path: "/dashboard/workflows" }
  ]

  return (
    <nav aria-label={t("nav:dashboard_sections_aria")} className={SIDEBAR_SEGMENTED_NAV_CLASS}>
      {subjects.map((subject) => (
        <Link
          className={`whitespace-nowrap px-1.5 py-1.5 text-center font-medium ${activeSubject === subject.key ? "bg-brand/10 text-brand ring-1 ring-inset ring-brand" : "text-gray-700 hover:bg-gray-50 dark:text-gray-200 dark:hover:bg-gray-800"}`}
          key={subject.key}
          onClick={onCloseDrawer}
          to={withRoutePrefix(subject.path, prefix)}
        >
          {subject.label}
        </Link>
      ))}
    </nav>
  )
}

function useShellSignOut(user: BootstrapPayload["current_user"] | undefined, prefix: string, onCloseDrawer: () => void, onNotice: (message: string) => void) {
  const { t } = useTranslation("nav")
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const [signingOut, setSigningOut] = useState(false)

  async function handleSignOut() {
    if (!user || signingOut) return false
    setSigningOut(true)
    try {
      const payload = await signOut()
      const currentBootstrap = queryClient.getQueryData<BootstrapPayload>(["bootstrap"])
      markPublicLocaleReconciled(user.locale)
      queryClient.clear()
      if (currentBootstrap) {
        queryClient.setQueryData<BootstrapPayload>(["bootstrap"], signedOutBootstrapPayload(currentBootstrap))
      }
      onCloseDrawer()
      navigate(withRoutePrefix(payload.redirect_to, prefix), { replace: true })
      return true
    } catch (_error) {
      setSigningOut(false)
      onNotice(t("nav:sign_out_failed"))
      return false
    }
  }

  return { signingOut, handleSignOut }
}

function SettingsPopup({
  collapsed,
  onCloseDrawer,
  onCustomizeSidebar,
  onNotice,
  prefix,
  showTeamProfile,
  user
}: {
  collapsed: boolean
  onCloseDrawer: () => void
  onCustomizeSidebar: () => void
  onNotice: (message: string | null) => void
  prefix: string
  showTeamProfile: boolean
  user: NonNullable<BootstrapPayload["current_user"]>
}) {
  const { t } = useTranslation("nav")
  const { signingOut, handleSignOut } = useShellSignOut(user, prefix, onCloseDrawer, onNotice)
  const [open, setOpen] = useState(false)
  const menuRef = useDismissiblePopup<HTMLDivElement>(open, () => setOpen(false))
  const appSettingsBridge = window.webkit?.messageHandlers?.syrusAppSettings

  return (
    <div className="relative" ref={menuRef}>
      <button
        aria-label={collapsed ? user.display_name : undefined}
        aria-expanded={open}
        aria-haspopup="menu"
        className={`${SETTINGS_TRIGGER_BASE_CLASS} ${collapsed ? "mx-auto w-9 justify-center px-0" : "w-full px-2"}`}
        onClick={() => setOpen((current) => !current)}
        type="button"
      >
        <UserIcon />
        {collapsed ? null : <span className="min-w-0 flex-1 truncate">{user.display_name}</span>}
        {collapsed ? null : <ChevronDownIcon className="rotate-180" />}
      </button>
      {open ? (
        <div className={SETTINGS_POPUP_MENU_CLASS}>
          <ThemePicker />
          <ColorThemePicker />
          <div className="my-1 border-t border-gray-100 dark:border-gray-800" />
          {collapsed ? null : (
            <button
              className={popupButtonClass()}
              onClick={() => {
                setOpen(false)
                onCustomizeSidebar()
              }}
              type="button"
            >
              {t("nav:sidebar_edit_enter")}
            </button>
          )}
          <Link className={popupLinkClass()} onClick={onCloseDrawer} to={`${prefix}/profiles/${user.id}`}>
            {t("nav:profile")}
          </Link>
          <Link className={popupLinkClass()} onClick={onCloseDrawer} to={`${prefix}/profile`}>
            {t("nav:settings")}
          </Link>
          <Link className={popupLinkClass()} onClick={onCloseDrawer} to={`${prefix}/instance`}>
            {t("nav:about_syrus")}
          </Link>
          {appSettingsBridge ? (
            <button
              className={popupButtonClass()}
              onClick={() => {
                appSettingsBridge.postMessage(null)
                setOpen(false)
                onCloseDrawer()
              }}
              type="button"
            >
              {t("nav:app_settings")}
            </button>
          ) : null}
          {user.admin ? (
            <Link
              className="block px-4 py-2 font-medium text-brand hover:bg-gray-50 dark:hover:bg-gray-800"
              onClick={onCloseDrawer}
              title={t("nav:admin_title")}
              to={`${prefix}/admin`}
            >
              {t("nav:admin")}
            </Link>
          ) : null}
          <div className="my-1 border-t border-gray-100 dark:border-gray-800" />
          <button className={popupButtonClass()} disabled={signingOut} onClick={handleSignOut} type="button">
            {t("nav:sign_out")}
          </button>
        </div>
      ) : null}
    </div>
  )
}

function signedOutBootstrapPayload(payload: BootstrapPayload): BootstrapPayload {
  return {
    ...payload,
    current_user: null,
    system_alerts: [],
    unread_notifications_count: 0
  }
}

const THEME_OPTIONS: Array<{ value: Theme; icon: () => ReactElement; labelKey: string }> = [
  { value: "light", icon: SunIcon, labelKey: "nav:light_mode" },
  { value: "dark", icon: MoonIcon, labelKey: "nav:dark_mode" },
  { value: "system", icon: SystemThemeIcon, labelKey: "nav:system_mode" }
]

function ThemePicker() {
  const { t } = useTranslation("nav")
  const { theme, setTheme } = useTheme()

  return (
    <div className="px-4 py-2" role="group" aria-label={t("nav:theme")}>
      <p className="mb-1.5 text-xs font-semibold uppercase tracking-wider text-gray-500 dark:text-gray-400">{t("nav:theme")}</p>
      <div className="grid grid-cols-3 gap-1 rounded border border-gray-200 p-1 dark:border-gray-700">
        {THEME_OPTIONS.map((option) => {
          const Icon = option.icon
          const active = theme === option.value
          return (
            <button
              aria-pressed={active}
              className={`flex flex-col items-center gap-1 rounded px-1 py-1.5 text-2xs font-medium ${active ? "bg-brand/10 text-brand" : "text-gray-600 hover:bg-gray-50 dark:text-gray-300 dark:hover:bg-gray-800"}`}
              key={option.value}
              onClick={() => setTheme(option.value)}
              type="button"
            >
              <Icon />
              {t(option.labelKey)}
            </button>
          )
        })}
      </div>
    </div>
  )
}

const TERRACOTTA_SLUG = "terracotta"

function ColorThemePicker() {
  const { t } = useTranslation("nav")
  const queryClient = useQueryClient()
  const { colorTheme, setColorTheme } = useTheme()
  const [expanded, setExpanded] = useState(false)
  const themesQuery = useQuery({ queryKey: ["themes", "picker"], queryFn: fetchThemePickerThemes, enabled: expanded, staleTime: Infinity })
  const themes = themesQuery.data?.themes ?? []

  const current = colorTheme ?? themes.find((option) => option.slug === TERRACOTTA_SLUG) ?? themes[0]
  if (!current) return null
  const inertAttributes = expanded ? {} : { inert: "" }

  return (
    <div className="px-4 py-2" role="group" aria-label={t("nav:color_theme")}>
      <button
        aria-expanded={expanded}
        aria-label={t("nav:color_theme_current", { name: current.name })}
        className={COLOR_THEME_TRIGGER_CLASS}
        onClick={() => setExpanded((value) => !value)}
        type="button"
      >
        <span
          aria-hidden="true"
          className="h-3.5 w-3.5 shrink-0 rounded-full border border-black/10 dark:border-white/20"
          style={{ backgroundColor: "swatch" in current ? current.swatch : current.tokens?.light?.brand }}
        />
        <span className="min-w-0 flex-1 truncate text-xs font-medium text-text-primary">{current.name}</span>
        <ChevronDownIcon className={`h-3.5 w-3.5 shrink-0 text-text-muted transition-transform ${expanded ? "rotate-180" : ""}`} />
      </button>
      <div
        {...inertAttributes}
        aria-hidden={!expanded}
        className={`grid overflow-hidden transition-[grid-template-rows,margin-top] duration-200 ease-out ${expanded ? "grid-rows-[1fr] mt-1.5" : "grid-rows-[0fr]"}`}
      >
        <div className={`min-h-0 overflow-hidden transition-opacity duration-150 ease-out ${expanded ? "opacity-100 delay-75" : "opacity-0"}`}>
          <div className="grid grid-cols-3 gap-1 rounded border border-border p-1">
            {themes.map((option) => {
              const active = colorTheme?.id === option.id
              return (
                <button
                  aria-pressed={active}
                  className={`flex flex-col items-center gap-1 rounded px-1 py-1.5 text-2xs font-medium ${active ? "bg-brand/10 text-brand" : "text-text-secondary hover:bg-surface-raised"}`}
                  key={option.id}
                  onClick={() =>
                    void queryClient
                      .fetchQuery({ queryKey: ["themes", option.id], queryFn: () => fetchTheme(option.id), staleTime: Infinity })
                      .then(({ theme }) => setColorTheme(theme))
                  }
                  type="button"
                >
                  <span
                    aria-hidden="true"
                    className="h-4 w-4 rounded-full border border-black/10 dark:border-white/20"
                    style={{ backgroundColor: option.swatch }}
                  />
                  <span className="w-full truncate text-center">{option.name}</span>
                </button>
              )
            })}
          </div>
        </div>
      </div>
    </div>
  )
}

// Nav badges come from whichever sidebar_page plugins declared a
// `badge_api_path`; core polls it and renders the number without knowing what
// is being counted. This used to be a hardcoded terminal-session query here,
// which meant core had to import the terminal API to draw its own sidebar.
export function useSidebarNavBadges(pages: SidebarPluginPage[], enabled: boolean): Record<string, number> {
  const badged = useMemo(() => pages.filter((page) => Boolean(page.badge_api_path)), [pages])

  const results = useQueries({
    queries: badged.map((page) => ({
      queryKey: ["sidebar_badge", page.id],
      queryFn: ({ signal }: { signal?: AbortSignal }) => {
        return getJson<{ count?: number }>(page.badge_api_path as string, { signal })
      },
      enabled,
      staleTime: 0,
      refetchInterval: enabled ? 10000 : (false as const)
    }))
  })

  return useMemo(() => {
    const badges: Record<string, number> = {}
    badged.forEach((page, index) => {
      const count = results[index]?.data?.count
      if (typeof count === "number") badges[page.id] = count
    })
    return badges
  }, [badged, results])
}
