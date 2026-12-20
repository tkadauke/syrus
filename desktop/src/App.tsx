import "./styles.css"
import { FormEvent, type KeyboardEvent as ReactKeyboardEvent, type RefObject, useCallback, useEffect, useRef, useState } from "react"
import { useQuery, useQueryClient } from "@tanstack/react-query"
import { RepoPicker } from "./RepoPicker"
import syrusIconUrl from "../assets/syrusIcon.png"
import { groupJobsByEpic, epicFullyImplemented } from "./inboxUtils"
import { applyTheme, writeCachedTheme } from "./theme"
import { t } from "./i18n"
import { ApiVersionError, checkJsonResponseVersion, readApiJson } from "../electron/apiVersion"

type AuthState = "loading" | "authenticated" | "setup"
type PreferencesTab = "account" | "projects"
type JobDetailTab = "summary" | "test-plan" | "feedback"
type PopoverNavigationState = { view: "inbox" } | { view: "job-detail"; jobId: number } | { view: "feedback"; jobId: number } | { view: "notifications" }
type CheckoutStatusByRepo = Record<string, SyrusCheckoutAvailability>
type ToastState = {
  kind: "success" | "error"
  message: string
  durationMs?: number
  copyCommand?: string
  actionLabel?: string
  actionUrl?: string
}
type RepoPathDraft = {
  id: string
  repoSlug: string
  localPath: string
}

const REFRESH_INTERVAL_MS = 30_000
const EMPTY_JOBS: SyrusJobItem[] = []
const INBOX_COLLAPSED_REPOS_KEY = "syrus.desktop.inbox.collapsed-repos"

const normalizeInstanceUrl = (url: string) => url.trim().replace(/\/+$/, "")
const appApiUrl = (baseUrl: string, path: string) => `${normalizeInstanceUrl(baseUrl)}${path}`

// Matches UNAUTHORIZED_MESSAGE in electron/main.ts (IPC only carries the
// message string, wrapped in "Error invoking remote method ..." noise).
// A 401 means the stored token went stale — opening the signed-in Syrus
// window is what re-mints it, so the UI leads there instead of to Retry.
const UNAUTHORIZED_MARKER = "Syrus rejected the saved sign-in"
const isUnauthorizedError = (error: unknown) => error instanceof Error && error.message.includes(UNAUTHORIZED_MARKER)

const jobTitle = (job: SyrusJobItem) => job.title || job.issue_title || `JOB-${job.id}`

type ApiErrorPayload = {
  error?:
    | {
        message?: string
      }
    | string
}

const responseErrorMessage = async (response: Response, fallback: string) => {
  try {
    const payload = await readApiJson<ApiErrorPayload>(response)
    if (typeof payload.error === "string") {
      return payload.error || fallback
    }

    return payload.error?.message || fallback
  } catch (error) {
    if (error instanceof ApiVersionError) throw error
    return fallback
  }
}

const submitJobFeedback = async (jobId: number, body: string) => {
  const desktopApi = window.syrusDesktop as Window["syrusDesktop"] & {
    submitJobFeedback?: (jobID: number, body: string) => Promise<void>
  }

  if (typeof desktopApi.submitJobFeedback === "function") {
    await desktopApi.submitJobFeedback(jobId, body)
    return
  }

  const credentials = await window.syrusDesktop.getCredentials()
  if (!credentials) {
    throw new Error("Connect Syrus before submitting feedback.")
  }

  const response = await fetch(appApiUrl(credentials.url, `/api/v1/app/jobs/${jobId}/chat_feedback`), {
    method: "POST",
    headers: {
      Authorization: `Bearer ${credentials.token.trim()}`,
      "Content-Type": "application/json"
    },
    body: JSON.stringify({ body })
  })

  if (!response.ok) {
    throw new Error(await responseErrorMessage(response, `Could not submit feedback for JOB-${jobId}.`))
  }
  await checkJsonResponseVersion(response)
}

const compareInboxJobs = (a: SyrusJobItem, b: SyrusJobItem) => {
  const repositoryComparison = (a.repository_slug || "").localeCompare(b.repository_slug || "")
  if (repositoryComparison !== 0) {
    return repositoryComparison
  }

  const epicComparison = (a.epic_id ?? Infinity) - (b.epic_id ?? Infinity)
  if (!Number.isNaN(epicComparison) && epicComparison !== 0) {
    return epicComparison
  }

  return b.id - a.id
}

const unreadBadgeLabel = (count: number) => (count > 9 ? "9+" : String(count))

const relativeTimestamp = (value: string) => {
  const timestamp = Date.parse(value)
  if (Number.isNaN(timestamp)) return ""

  const elapsedSeconds = Math.max(0, Math.floor((Date.now() - timestamp) / 1000))
  if (elapsedSeconds < 60) return "just now"

  const elapsedMinutes = Math.floor(elapsedSeconds / 60)
  if (elapsedMinutes < 60) return `${elapsedMinutes}m ago`

  const elapsedHours = Math.floor(elapsedMinutes / 60)
  if (elapsedHours < 24) return `${elapsedHours}h ago`

  const elapsedDays = Math.floor(elapsedHours / 24)
  if (elapsedDays < 30) return `${elapsedDays}d ago`

  return new Date(timestamp).toLocaleDateString()
}

function BlockMarkdown({ text }: { text: string }) {
  const paragraphs = text.trim().split(/\n\n+/)
  return (
    <>
      {paragraphs.map((para, i) => (
        <p key={i} className="block-markdown__para">
          <InlineMarkdown text={para.replace(/\n/g, " ")} />
        </p>
      ))}
    </>
  )
}

const notificationKindIconClass = (kind: string) => {
  if (kind.includes("failed")) return "bg-red-50 text-red-600 dark:bg-red-950 dark:text-red-300"
  if (kind.includes("merged") || kind.includes("completed")) return "bg-emerald-50 text-emerald-600 dark:bg-emerald-950 dark:text-emerald-300"
  if (kind.includes("implemented") || kind.includes("addressed")) return "bg-blue-50 text-blue-600 dark:bg-blue-950 dark:text-blue-300"
  return "bg-slate-100 text-slate-500 dark:bg-slate-800 dark:text-slate-400"
}

const groupJobsByRepository = (jobs: SyrusJobItem[]) => {
  const groups = new Map<string, { repositorySlug: string; repositoryId?: number; jobs: SyrusJobItem[] }>()

  for (const job of [...jobs].sort(compareInboxJobs)) {
    const repositorySlug = job.repository_slug || "Unknown repository"
    const group = groups.get(repositorySlug)
    if (group) {
      group.jobs.push(job)
    } else {
      groups.set(repositorySlug, { repositorySlug, repositoryId: job.repository_id, jobs: [job] })
    }
  }

  return Array.from(groups.values()).sort((a, b) => a.repositorySlug.localeCompare(b.repositorySlug))
}

function readCollapsedRepos(): Set<string> {
  try {
    const raw = localStorage.getItem(INBOX_COLLAPSED_REPOS_KEY)
    if (!raw) return new Set()

    const parsed = JSON.parse(raw)
    if (Array.isArray(parsed)) return new Set(parsed as string[])
  } catch {
    // Ignore unavailable storage or malformed persisted state.
  }

  return new Set()
}

const isMacPlatform = () => /Mac|iPhone|iPad|iPod/.test(navigator.platform)

const modifierLabels: Record<string, string> = {
  Command: "⌘",
  Cmd: "⌘",
  CommandOrControl: isMacPlatform() ? "⌘" : "Ctrl+",
  Control: isMacPlatform() ? "⌃" : "Ctrl+",
  Ctrl: isMacPlatform() ? "⌃" : "Ctrl+",
  Shift: isMacPlatform() ? "⇧" : "Shift+",
  Alt: isMacPlatform() ? "⌥" : "Alt+",
  Option: isMacPlatform() ? "⌥" : "Alt+"
}

const keyLabels: Record<string, string> = {
  Backspace: "⌫",
  Delete: "⌦",
  Enter: "↵",
  Esc: "Esc",
  Escape: "Esc",
  Space: "Space",
  Up: "↑",
  Down: "↓",
  Left: "←",
  Right: "→",
  Plus: "+"
}

const displayHotkey = (hotkey: string) => {
  const trimmedHotkey = hotkey.trim()
  if (trimmedHotkey === "") {
    return "Not set"
  }

  return trimmedHotkey
    .split("+")
    .filter(Boolean)
    .map((part) => modifierLabels[part] ?? keyLabels[part] ?? part)
    .join(isMacPlatform() ? "" : "")
}

const acceleratorKeyFromEvent = (event: ReactKeyboardEvent<HTMLElement>) => {
  if (["Control", "Shift", "Alt", "Meta"].includes(event.key)) {
    return ""
  }

  if (event.code === "Space") {
    return "Space"
  }

  if (/^Key[A-Z]$/.test(event.code)) {
    return event.code.slice(3)
  }

  if (/^Digit[0-9]$/.test(event.code)) {
    return event.code.slice(5)
  }

  if (/^F([1-9]|1[0-9]|2[0-4])$/.test(event.code)) {
    return event.code
  }

  const keyMap: Record<string, string> = {
    ArrowUp: "Up",
    ArrowDown: "Down",
    ArrowLeft: "Left",
    ArrowRight: "Right",
    Escape: "Esc",
    " ": "Space",
    "+": "Plus"
  }

  if (keyMap[event.key]) {
    return keyMap[event.key]
  }

  if (event.key.length === 1) {
    return event.key.toUpperCase()
  }

  return event.key
}

const acceleratorFromEvent = (event: ReactKeyboardEvent<HTMLElement>) => {
  const key = acceleratorKeyFromEvent(event)
  if (!key) {
    return ""
  }

  const modifiers: string[] = []
  if (event.metaKey) {
    modifiers.push("Command")
  }
  if (event.ctrlKey) {
    modifiers.push("Control")
  }
  if (event.altKey) {
    modifiers.push("Alt")
  }
  if (event.shiftKey) {
    modifiers.push("Shift")
  }

  return [...modifiers, key].join("+")
}

function RefreshIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="M21 12a9 9 0 0 1-15.4 6.4L3 16" />
      <path d="M3 21v-5h5" />
      <path d="M3 12a9 9 0 0 1 15.4-6.4L21 8" />
      <path d="M21 3v5h-5" />
    </svg>
  )
}

function EyeIcon({ crossed = false }: { crossed?: boolean }) {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="M2 12s3.5-6 10-6 10 6 10 6-3.5 6-10 6-10-6-10-6Z" />
      <circle cx="12" cy="12" r="2.5" />
      {crossed ? <path d="M4 4l16 16" /> : null}
    </svg>
  )
}

function ExternalIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="M15 3h6v6" />
      <path d="M10 14 21 3" />
      <path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" />
    </svg>
  )
}

function GitPullRequestIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <circle cx="18" cy="18" r="3" />
      <circle cx="6" cy="6" r="3" />
      <path d="M6 9v12" />
      <path d="M18 15V8a2 2 0 0 0-2-2h-5" />
      <path d="m14 9-3-3 3-3" />
    </svg>
  )
}

function TerminalIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="m4 17 6-6-6-6" />
      <path d="M12 19h8" />
    </svg>
  )
}

function ChatIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="M21 15a4 4 0 0 1-4 4H8l-5 3V7a4 4 0 0 1 4-4h10a4 4 0 0 1 4 4z" />
    </svg>
  )
}

function ComposeIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="M12 5v14" />
      <path d="M5 12h14" />
    </svg>
  )
}

function BellIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" fill="none" viewBox="0 0 24 24">
      <path
        d="M6.75 10.75a5.25 5.25 0 0 1 10.5 0v3.5l1.5 2.25h-13.5l1.5-2.25v-3.5ZM10 19.25h4"
        stroke="currentColor"
        strokeLinecap="round"
        strokeLinejoin="round"
        strokeWidth="1.8"
      />
    </svg>
  )
}

function WarningIcon({ className = "h-4 w-4" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="none" viewBox="0 0 24 24">
      <path d="M12 8v5" stroke="currentColor" strokeLinecap="round" strokeWidth="2" />
      <path d="M12 17h.01" stroke="currentColor" strokeLinecap="round" strokeWidth="2.5" />
      <path
        d="M10.4 4.4 2.9 17.2A2 2 0 0 0 4.6 20h14.8a2 2 0 0 0 1.7-2.8L13.7 4.4a1.9 1.9 0 0 0-3.3 0Z"
        stroke="currentColor"
        strokeLinejoin="round"
        strokeWidth="1.8"
      />
    </svg>
  )
}

function NotificationBadge({ children }: { children: string }) {
  return <span className="notification-badge">{children}</span>
}

function CheckIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.25">
      <path d="M20 6 9 17l-5-5" />
    </svg>
  )
}

function MoreIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <circle cx="12" cy="12" r="1" />
      <circle cx="19" cy="12" r="1" />
      <circle cx="5" cy="12" r="1" />
    </svg>
  )
}

function BackIcon() {
  return (
    <svg aria-hidden="true" className="h-4 w-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2">
      <path d="m15 18-6-6 6-6" />
    </svg>
  )
}

function CopyIcon({ className = "" }: { className?: string }) {
  return (
    <svg aria-hidden="true" className={className} fill="none" viewBox="0 0 20 20">
      <rect height="11" rx="2" stroke="currentColor" strokeWidth="1.8" width="11" x="6" y="3" />
      <path d="M3 7v8a2 2 0 0 0 2 2h8" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" />
    </svg>
  )
}

function CloseIcon({ className = "h-4 w-4" }: { className?: string }) {
  return (
    <svg
      aria-hidden="true"
      className={className}
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="2"
      viewBox="0 0 24 24"
    >
      <path d="M6 6l12 12" />
      <path d="M18 6 6 18" />
    </svg>
  )
}

function DisclosureIcon({ collapsed }: { collapsed: boolean }) {
  return (
    <svg
      aria-hidden="true"
      className={["job-group__chevron", collapsed ? "job-group__chevron--collapsed" : ""].filter(Boolean).join(" ")}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="2"
    >
      <path d="m6 9 6 6 6-6" />
    </svg>
  )
}

function CheckoutIcon({ className = "h-3.5 w-3.5" }: { className?: string }) {
  return (
    <svg
      aria-hidden="true"
      className={className}
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="2"
      viewBox="0 0 24 24"
    >
      <path d="M12 3v12" />
      <path d="m8 11 4 4 4-4" />
      <path d="M5 21h14" />
    </svg>
  )
}

function HeaderBrand({ title, instanceUrl }: { title: string; instanceUrl: string }) {
  const normalizedUrl = normalizeInstanceUrl(instanceUrl)

  return (
    <button
      type="button"
      className="header-brand"
      title={t("renderer.open_url", { url: normalizedUrl })}
      aria-label={t("renderer.open_in_syrus", { title })}
      onClick={() => void window.syrusDesktop.openInSyrus()}
    >
      <img alt="" className="header-brand__logo" src={syrusIconUrl} />
      <span className="min-w-0">
        <span className="block truncate text-sm font-bold leading-5 text-slate-950 dark:text-slate-100">{title}</span>
        <span className="block truncate text-xs text-slate-500 dark:text-slate-400">{normalizedUrl}</span>
      </span>
    </button>
  )
}

const statusTone = (state: string) => {
  switch (state) {
    case "approved":
    case "closed":
    case "implemented":
    case "succeeded":
      return "bg-emerald-50 text-emerald-700 ring-emerald-200 dark:bg-emerald-950 dark:text-emerald-300 dark:ring-emerald-800"
    case "failed":
      return "bg-red-50 text-red-700 ring-red-200 dark:bg-red-950 dark:text-red-300 dark:ring-red-800"
    case "landing":
    case "queued":
    case "running":
      return "bg-blue-50 text-blue-700 ring-blue-200 dark:bg-blue-950 dark:text-blue-300 dark:ring-blue-800"
    default:
      return "bg-slate-100 text-slate-700 ring-slate-200 dark:bg-slate-800 dark:text-slate-300 dark:ring-slate-700"
  }
}

const statusLabel = (state: string) => state.replace(/_/g, " ")

function StatusPill({ state, className = "" }: { state: string; className?: string }) {
  const classes = [
    "inline-flex items-center whitespace-nowrap rounded-full px-1.5 py-0.5 text-[11px] font-medium capitalize leading-4 ring-1",
    statusTone(state),
    className
  ]
    .filter(Boolean)
    .join(" ")

  return <span className={classes}>{statusLabel(state)}</span>
}

export function InboxView({ instanceUrl }: { instanceUrl: string }) {
  const queryClient = useQueryClient()
  const [navigation, setNavigation] = useState<PopoverNavigationState>({ view: "inbox" })
  const [checkoutStatusByRepo, setCheckoutStatusByRepo] = useState<CheckoutStatusByRepo>({})
  const [localStatus, setLocalStatus] = useState<SyrusLocalStatus | null>(null)
  const [pendingApprovals, setPendingApprovals] = useState<Set<number>>(() => new Set())
  const [toast, setToast] = useState<ToastState | null>(null)
  const [isComposeOpen, setIsComposeOpen] = useState(false)
  const [collapsedRepositorySlugs, setCollapsedRepositorySlugs] = useState<Set<string>>(readCollapsedRepos)
  const [collapsedEpics, setCollapsedEpics] = useState<Set<number>>(new Set())
  const [retryingJobID, setRetryingJobID] = useState<number | null>(null)
  const [feedbackBody, setFeedbackBody] = useState("")
  const [feedbackSubmitting, setFeedbackSubmitting] = useState(false)
  const [feedbackError, setFeedbackError] = useState<string | null>(null)
  const toastTimerRef = useRef<number | null>(null)
  const [isMarkingAllNotificationsRead, setIsMarkingAllNotificationsRead] = useState(false)
  const [installingCliFromBanner, setInstallingCliFromBanner] = useState(false)
  const [isCheckingOut, setIsCheckingOut] = useState(false)
  const composeRef = useRef<HTMLElement>(null)
  const composeButtonRef = useRef<HTMLButtonElement>(null)
  const feedbackSubmitButtonRef = useRef<HTMLButtonElement>(null)
  const inboxQuery = useQuery({
    queryKey: ["inbox-jobs", instanceUrl],
    queryFn: () => window.syrusDesktop.fetchInboxJobs(),
    refetchInterval: REFRESH_INTERVAL_MS
  })
  const cliStatusQuery = useQuery({
    queryKey: ["syrus-cli-status"],
    queryFn: () => window.syrusDesktop.syrusCliStatus()
  })
  const bootstrapQuery = useQuery({
    queryKey: ["bootstrap", instanceUrl],
    queryFn: () => window.syrusDesktop.fetchBootstrap(),
    staleTime: REFRESH_INTERVAL_MS
  })
  const unreadCountQuery = useQuery({
    queryKey: ["notification-unread-count", instanceUrl],
    queryFn: () => window.syrusDesktop.fetchNotificationUnreadCount(),
    refetchInterval: REFRESH_INTERVAL_MS,
    staleTime: REFRESH_INTERVAL_MS
  })
  const isAdmin = bootstrapQuery.data?.current_user?.admin === true
  const adminControlsQuery = useQuery({
    queryKey: ["admin-controls", instanceUrl],
    queryFn: () => window.syrusDesktop.fetchAdminControls(),
    enabled: isAdmin,
    refetchInterval: isAdmin ? REFRESH_INTERVAL_MS : false
  })
  const jobs = inboxQuery.data ?? EMPTY_JOBS
  const detailJobId = navigation.view === "job-detail" || navigation.view === "feedback" ? navigation.jobId : null
  const detailQuery = useQuery({
    queryKey: ["job-detail", instanceUrl, detailJobId],
    queryFn: () => window.syrusDesktop.fetchJobDetail(detailJobId ?? 0),
    enabled: detailJobId !== null,
    refetchInterval: detailJobId !== null ? REFRESH_INTERVAL_MS : false
  })
  const notificationsQuery = useQuery({
    queryKey: ["notifications", instanceUrl],
    queryFn: () => window.syrusDesktop.fetchNotifications(),
    enabled: navigation.view === "notifications",
    refetchOnMount: "always",
    staleTime: 15_000
  })
  const unreadCount = notificationsQuery.data?.unread_count ?? unreadCountQuery.data ?? bootstrapQuery.data?.unread_notifications_count ?? 0

  const clearToastTimer = () => {
    if (toastTimerRef.current) {
      window.clearTimeout(toastTimerRef.current)
      toastTimerRef.current = null
    }
  }

  const clearToast = () => {
    clearToastTimer()
    setToast(null)
  }

  const showToast = (nextToast: ToastState, durationMs = nextToast.kind === "success" ? 2800 : 5000) => {
    clearToastTimer()
    setToast({ ...nextToast, durationMs })
  }

  const showErrorToast = (message: string) => {
    showToast({ kind: "error", message })
  }

  const refreshLocalStatus = useCallback(async () => {
    try {
      setLocalStatus(await window.syrusDesktop.localStatus())
    } catch {
      setLocalStatus(null)
    }
  }, [])

  useEffect(() => {
    if (!toast) {
      clearToastTimer()
      return
    }

    toastTimerRef.current = window.setTimeout(
      () => {
        toastTimerRef.current = null
        setToast(null)
      },
      toast.durationMs ?? (toast.kind === "success" ? 2800 : 5000)
    )

    return clearToastTimer
  }, [toast])

  useEffect(() => {
    void refreshLocalStatus()

    const refreshOnFocus = () => {
      void refreshLocalStatus()
    }

    window.addEventListener("focus", refreshOnFocus)
    return () => window.removeEventListener("focus", refreshOnFocus)
  }, [refreshLocalStatus])

  useEffect(() => {
    try {
      localStorage.setItem(INBOX_COLLAPSED_REPOS_KEY, JSON.stringify([...collapsedRepositorySlugs]))
    } catch {
      // Ignore unavailable storage, private mode, or quota errors.
    }
  }, [collapsedRepositorySlugs])

  useEffect(() => {
    const count = notificationsQuery.data?.unread_count
    if (typeof count === "number") {
      queryClient.setQueryData(["notification-unread-count", instanceUrl], count)
    }
  }, [instanceUrl, notificationsQuery.data?.unread_count, queryClient])

  useEffect(() => {
    const unsubscribe = window.syrusDesktop.onNotificationEvent(() => {
      void unreadCountQuery.refetch()
      if (navigation.view === "notifications") {
        void notificationsQuery.refetch()
      }
    })

    return unsubscribe
  }, [navigation.view, notificationsQuery, unreadCountQuery])

  useEffect(() => {
    return window.syrusDesktop.onNavigateToJob((jobId) => {
      setNavigation({ view: "job-detail", jobId })
      setIsComposeOpen(false)
    })
  }, [])

  // Mirrors the web app's persisted theme preference — no independent
  // desktop picker. Applies + caches it once bootstrap resolves, and while
  // the effective preference is "system" (explicit or unset), keeps it in
  // sync with a live OS theme change without waiting for the next poll.
  const userTheme = bootstrapQuery.data?.current_user?.theme
  useEffect(() => {
    if (!bootstrapQuery.isSuccess) {
      return
    }

    applyTheme(userTheme)
    writeCachedTheme(userTheme ?? "system")

    if (userTheme === "light" || userTheme === "dark" || typeof window.matchMedia !== "function") {
      return
    }

    const media = window.matchMedia("(prefers-color-scheme: dark)")
    const handleChange = () => applyTheme(userTheme)
    media.addEventListener("change", handleChange)
    return () => media.removeEventListener("change", handleChange)
  }, [bootstrapQuery.isSuccess, userTheme])

  useEffect(() => {
    if (jobs.length === 0) {
      setCheckoutStatusByRepo({})
      return
    }

    let isMounted = true
    const repoSlugs = Array.from(new Set(jobs.map((job) => job.repository_slug).filter(Boolean)))

    Promise.all(
      repoSlugs.map(async (repoSlug) => {
        const status = await window.syrusDesktop.checkoutAvailability(repoSlug)
        return [repoSlug, status] as const
      })
    )
      .then((entries) => {
        if (isMounted) {
          setCheckoutStatusByRepo(Object.fromEntries(entries))
        }
      })
      .catch(() => {
        if (isMounted) {
          setCheckoutStatusByRepo({})
        }
      })

    return () => {
      isMounted = false
    }
  }, [jobs])

  useEffect(() => {
    const unsubscribe = window.syrusDesktop.onDesktopSettingsUpdated(() => {
      void cliStatusQuery.refetch()
      void inboxQuery.refetch()
    })

    return unsubscribe
  }, [cliStatusQuery, inboxQuery])

  const openJob = (job: SyrusJobItem) => {
    // "Open in Syrus" means the app window, not the default browser.
    void window.syrusDesktop.openInSyrus(`/jobs/${job.id}`)
  }

  const openJobDetail = (job: SyrusJobItem) => {
    setNavigation({ view: "job-detail", jobId: job.id })
    setIsComposeOpen(false)
  }

  const openNotifications = () => {
    setNavigation({ view: "notifications" })
    setIsComposeOpen(false)
    void notificationsQuery.refetch()
  }

  const openFeedback = (job: SyrusJobItem) => {
    clearToast()
    setFeedbackBody("")
    setFeedbackError(null)
    setNavigation({ view: "feedback", jobId: job.id })
    setIsComposeOpen(false)
  }

  const openPullRequest = (job: SyrusJobItem) => {
    if (job.pr_url) {
      void window.syrusDesktop.openExternal(job.pr_url)
    }
  }

  const openChat = (originChat: SyrusJobOriginChat) => {
    void window.syrusDesktop.openInSyrus(`/app-shell/chats/${originChat.chat_session_id}#message-${originChat.message_id}`)
  }

  const openRepository = (repositoryId?: number) => {
    if (repositoryId) {
      void window.syrusDesktop.openInSyrus(`/repositories/${repositoryId}`)
    }
  }

  const updateNotificationsCache = (payload: SyrusNotificationsPayload) => {
    queryClient.setQueryData(["notifications", instanceUrl], payload)
    queryClient.setQueryData(["notification-unread-count", instanceUrl], payload.unread_count)
  }

  const updateNotificationReadCache = (payload: SyrusNotificationPayload) => {
    queryClient.setQueryData<SyrusNotificationsPayload>(["notifications", instanceUrl], (current) => {
      if (!current) return current

      return {
        ...current,
        unread_count: payload.unread_count,
        notifications: current.notifications.map((notification) => (notification.id === payload.notification.id ? payload.notification : notification))
      }
    })
    queryClient.setQueryData(["notification-unread-count", instanceUrl], payload.unread_count)
  }

  const markAllNotificationsRead = async () => {
    setIsMarkingAllNotificationsRead(true)

    try {
      updateNotificationsCache(await window.syrusDesktop.markAllNotificationsRead())
    } catch (error) {
      showErrorToast(error instanceof Error ? error.message : t("renderer.mark_notifications_failed"))
    } finally {
      setIsMarkingAllNotificationsRead(false)
    }
  }

  const openNotification = async (notification: SyrusNotificationRecord) => {
    try {
      updateNotificationReadCache(await window.syrusDesktop.markNotificationRead(notification.id))
    } catch (error) {
      showErrorToast(error instanceof Error ? error.message : t("renderer.mark_notification_failed"))
    }

    if (notification.job_id) {
      setNavigation({ view: "job-detail", jobId: notification.job_id })
    } else if (notification.pr_url) {
      void window.syrusDesktop.openExternal(notification.pr_url)
    }
  }

  const toggleRepositoryGroup = (repositorySlug: string) => {
    setCollapsedRepositorySlugs((current) => {
      const next = new Set(current)
      if (next.has(repositorySlug)) {
        next.delete(repositorySlug)
      } else {
        next.add(repositorySlug)
      }
      return next
    })
  }

  const toggleEpic = (epicId: number) => {
    setCollapsedEpics((current) => {
      const next = new Set(current)
      if (next.has(epicId)) {
        next.delete(epicId)
      } else {
        next.add(epicId)
      }
      return next
    })
  }

  const checkoutEpicComplete = async (epicId: number, repoSlug: string) => {
    const command = `syrus checkout EPIC-${epicId} --complete`
    clearToast()
    setIsCheckingOut(true)

    try {
      await window.syrusDesktop.checkoutJob({
        jobRef: `EPIC-${epicId}`,
        repoSlug,
        branchName: "",
        extraArgs: ["--complete"]
      })
      await refreshLocalStatus()
      showToast({ kind: "success", message: t("renderer.checked_out_ref", { ref: `EPIC-${epicId}` }) }, 4000)
    } catch (checkoutError) {
      showToast(
        {
          kind: "error",
          message: checkoutError instanceof Error ? checkoutError.message : t("renderer.epic_checkout_failed"),
          copyCommand: command
        },
        7000
      )
    } finally {
      setIsCheckingOut(false)
    }
  }

  const installCliFromBanner = async () => {
    setInstallingCliFromBanner(true)
    clearToast()
    try {
      const result = await window.syrusDesktop.installSyrusCli()
      if (result.installed) {
        showToast(
          {
            kind: "success",
            message: result.onPath
              ? t("renderer.cli_ready")
              : window.syrusDesktop.platform === "win32"
                ? t("renderer.cli_new_terminal")
                : t("renderer.cli_add_path")
          },
          7000
        )
        void cliStatusQuery.refetch()
      } else {
        showToast({ kind: "error", message: result.error ?? t("renderer.cli_install_failed") }, 7000)
      }
    } finally {
      setInstallingCliFromBanner(false)
    }
  }

  const checkoutJob = async (job: SyrusJobItem) => {
    const command = `syrus checkout JOB-${job.id}`
    clearToast()
    setIsCheckingOut(true)

    try {
      const result = await window.syrusDesktop.checkoutJob({
        jobRef: `JOB-${job.id}`,
        repoSlug: job.repository_slug,
        branchName: job.branch_name
      })
      await refreshLocalStatus()
      showToast({ kind: "success", message: t("renderer.checked_out_ref", { ref: result.branchName }) }, 4000)
      setNavigation({ view: "job-detail", jobId: job.id })
    } catch (checkoutError) {
      showToast(
        {
          kind: "error",
          message: checkoutError instanceof Error ? checkoutError.message : t("renderer.local_checkout_failed"),
          copyCommand: command
        },
        7000
      )
    } finally {
      setIsCheckingOut(false)
    }
  }

  const approveJob = async (job: SyrusJobItem) => {
    clearToast()
    setPendingApprovals((current) => new Set(current).add(job.id))

    try {
      await window.syrusDesktop.approveJob(job.id, job.entity_revision)
      queryClient.setQueryData<SyrusJobItem[]>(["inbox-jobs", instanceUrl], (currentJobs = []) =>
        currentJobs.map((currentJob) => (currentJob.id === job.id ? { ...currentJob, state: "approved", summary_state: "approved" } : currentJob))
      )
      showToast({ kind: "success", message: t("renderer.job_approved", { ref: `JOB-${job.id}` }) })
      void inboxQuery.refetch()
    } catch (approvalError) {
      showToast({
        kind: "error",
        message: approvalError instanceof Error ? approvalError.message : t("renderer.approve_failed", { ref: `JOB-${job.id}` })
      })
    } finally {
      setPendingApprovals((current) => {
        const next = new Set(current)
        next.delete(job.id)
        return next
      })
    }
  }

  const retryJob = async (job: SyrusJobItem) => {
    clearToast()
    setRetryingJobID(job.id)

    try {
      await window.syrusDesktop.retryJob(job.id)
      showToast({ kind: "success", message: t("renderer.queued_retry", { ref: `JOB-${job.id}` }) })
      window.setTimeout(() => {
        void inboxQuery.refetch()
      }, 900)
    } catch (retryError) {
      showToast({
        kind: "error",
        message: retryError instanceof Error ? retryError.message : t("renderer.retry_failed", { ref: `JOB-${job.id}` })
      })
    } finally {
      setRetryingJobID(null)
    }
  }

  const submitFeedback = async () => {
    if (navigation.view !== "feedback") {
      return
    }

    const jobId = navigation.jobId
    const body = feedbackBody.trim()
    if (!body || feedbackSubmitting) {
      return
    }

    setFeedbackSubmitting(true)
    setFeedbackError(null)

    try {
      await submitJobFeedback(jobId, body)
      showToast({ kind: "success", message: t("renderer.feedback_submitted") }, 1800)
      setFeedbackBody("")
      void detailQuery.refetch()
      void inboxQuery.refetch()
      window.setTimeout(() => {
        setNavigation({ view: "job-detail", jobId })
      }, 800)
    } catch (submitError) {
      setFeedbackError(submitError instanceof Error ? submitError.message : t("renderer.feedback_failed"))
    } finally {
      setFeedbackSubmitting(false)
    }
  }

  const copyToastCommand = () => {
    if (toast?.copyCommand) {
      void window.syrusDesktop.copyText(toast.copyCommand)
    }
  }

  const openToastAction = () => {
    if (toast?.actionUrl) {
      // Toast actions are "Open in Syrus" links to instance pages — the app
      // window, not the browser (main refuses cross-origin targets).
      void window.syrusDesktop.openInSyrus(toast.actionUrl)
    }
  }

  useEffect(() => {
    if (!isComposeOpen) {
      return
    }

    const collapseOnEscape = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        setIsComposeOpen(false)
      }
    }

    const collapseOnOutsideClick = (event: MouseEvent) => {
      const target = event.target as Node
      if (!composeRef.current?.contains(target) && !composeButtonRef.current?.contains(target)) {
        setIsComposeOpen(false)
      }
    }

    const collapseOnBlur = () => setIsComposeOpen(false)

    document.addEventListener("keydown", collapseOnEscape)
    document.addEventListener("mousedown", collapseOnOutsideClick)
    window.addEventListener("blur", collapseOnBlur)

    return () => {
      document.removeEventListener("keydown", collapseOnEscape)
      document.removeEventListener("mousedown", collapseOnOutsideClick)
      window.removeEventListener("blur", collapseOnBlur)
    }
  }, [isComposeOpen])

  const handleComposeSuccess = (result: SyrusCreateJobResponse, repoSlug: string) => {
    setIsComposeOpen(false)
    showToast(
      {
        kind: "success",
        message: t("renderer.job_queued", { repository: repoSlug }),
        actionLabel: t("renderer.open_syrus"),
        actionUrl: `${normalizeInstanceUrl(instanceUrl)}${result.redirect_to}`
      },
      7000
    )
    void inboxQuery.refetch()
  }

  const cliMissing = cliStatusQuery.data?.available === false
  // The app package itself carries no CLI binary (a build shipped without
  // Resources/cli) — the banner's install button could only throw ENOENT,
  // so show manual guidance instead.
  const cliBundleMissing = cliStatusQuery.data?.bundledAvailable === false
  const checkedOutJobId = localStatus && localStatus.job_id > 0 ? localStatus.job_id : null
  const checkedOutJob = checkedOutJobId ? jobs.find((job) => job.id === checkedOutJobId) : undefined
  const checkedOutJobVisible = Boolean(checkedOutJob && !collapsedRepositorySlugs.has(checkedOutJob.repository_slug))

  return (
    <main className="relative flex h-screen min-h-screen flex-col bg-slate-50 text-slate-950 dark:bg-slate-950 dark:text-slate-100">
      {isCheckingOut && (
        <div
          role="status"
          aria-label={t("renderer.checking_out")}
          className="absolute inset-0 z-50 flex items-center justify-center bg-slate-100/80 dark:bg-slate-900/80"
        >
          <svg aria-hidden="true" className="h-8 w-8 animate-spin text-slate-400 dark:text-slate-500" viewBox="0 0 24 24" fill="none">
            <circle cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" className="opacity-25" />
            <path fill="currentColor" className="opacity-75" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4z" />
          </svg>
        </div>
      )}
      <header
        className={
          navigation.view === "feedback"
            ? "relative flex items-center justify-between border-b border-slate-200 bg-white px-4 py-3 dark:border-slate-800 dark:bg-slate-900"
            : "flex items-center justify-between border-b border-slate-200 bg-white px-4 py-3 dark:border-slate-800 dark:bg-slate-900"
        }
      >
        {navigation.view === "feedback" ? (
          <>
            <button
              type="button"
              className="icon-button"
              title={t("common.back")}
              aria-label={t("common.back")}
              onClick={() => setNavigation({ view: "job-detail", jobId: navigation.jobId })}
            >
              <BackIcon />
            </button>
            <div className="absolute left-1/2 -translate-x-1/2 text-sm font-semibold leading-5 text-slate-900 dark:text-slate-100">
              {t("renderer.feedback")}
            </div>
            <button
              type="button"
              className="feedback-submit-button"
              disabled={feedbackBody.trim() === "" || feedbackSubmitting}
              ref={feedbackSubmitButtonRef}
              onClick={() => void submitFeedback()}
            >
              {feedbackSubmitting ? t("renderer.sending") : t("renderer.submit")}
            </button>
          </>
        ) : navigation.view === "notifications" ? (
          <>
            <div className="flex w-24 items-center">
              <button
                type="button"
                className="icon-button"
                title={t("common.back")}
                aria-label={t("common.back")}
                onClick={() => setNavigation({ view: "inbox" })}
              >
                <BackIcon />
              </button>
            </div>
            <div className="min-w-0 flex-1 truncate text-center text-sm font-semibold leading-5 text-slate-950 dark:text-slate-100">
              {t("renderer.notifications")}
            </div>
            <div className="flex min-w-24 justify-end">
              <button
                type="button"
                className="notification-header-action"
                disabled={isMarkingAllNotificationsRead || unreadCount <= 0 || (notificationsQuery.data?.notifications.length ?? 0) === 0}
                onClick={() => void markAllNotificationsRead()}
              >
                {t("renderer.mark_all_read")}
              </button>
            </div>
          </>
        ) : (
          <>
            <div className="flex min-w-0 items-center gap-2">
              {navigation.view === "job-detail" ? (
                <button
                  type="button"
                  className="icon-button"
                  title={t("common.back")}
                  aria-label={t("common.back")}
                  onClick={() => setNavigation({ view: "inbox" })}
                >
                  <BackIcon />
                </button>
              ) : null}
              <HeaderBrand title="Syrus" instanceUrl={instanceUrl} />
            </div>
            <div className="flex shrink-0 items-center gap-1">
              {navigation.view === "inbox" ? (
                <>
                  <button
                    type="button"
                    className="icon-button"
                    title={t(isComposeOpen ? "renderer.close_compose" : "renderer.compose_job")}
                    aria-label={t(isComposeOpen ? "renderer.close_compose" : "renderer.compose_job")}
                    aria-pressed={isComposeOpen}
                    ref={composeButtonRef}
                    onClick={() => setIsComposeOpen((open) => !open)}
                  >
                    <ComposeIcon />
                  </button>
                  <button
                    type="button"
                    className="icon-button icon-button--badged"
                    title={t("renderer.notifications")}
                    aria-label={t("renderer.notifications")}
                    onClick={openNotifications}
                  >
                    <BellIcon />
                    {unreadCount > 0 ? <NotificationBadge>{unreadBadgeLabel(unreadCount)}</NotificationBadge> : null}
                  </button>
                </>
              ) : null}
              <button
                type="button"
                className="icon-button"
                title={t(navigation.view === "job-detail" ? "renderer.refresh_job" : "renderer.refresh_inbox")}
                aria-label={t(navigation.view === "job-detail" ? "renderer.refresh_job" : "renderer.refresh_inbox")}
                disabled={navigation.view === "job-detail" ? detailQuery.isFetching : inboxQuery.isFetching}
                onClick={() => {
                  if (navigation.view === "job-detail") {
                    void detailQuery.refetch()
                  } else {
                    void inboxQuery.refetch()
                  }
                }}
              >
                <RefreshIcon />
              </button>
            </div>
          </>
        )}
      </header>

      {cliMissing ? (
        <div
          className="flex items-center justify-between gap-3 border-b border-amber-200 bg-amber-50 px-4 py-2.5 text-sm leading-5 text-amber-900 dark:border-amber-900 dark:bg-amber-950 dark:text-amber-200"
          data-testid="cli-missing-banner"
        >
          {cliBundleMissing ? (
            <span>{t("renderer.cli_bundle_missing")}</span>
          ) : (
            <>
              <span>{t("renderer.cli_install_required")}</span>
              <button
                type="button"
                className="shrink-0 rounded-md border border-amber-300 bg-white px-2.5 py-1 text-xs font-semibold text-amber-900 hover:bg-amber-100 disabled:opacity-60 dark:border-amber-800 dark:bg-slate-900 dark:text-amber-200 dark:hover:bg-amber-950"
                disabled={installingCliFromBanner}
                onClick={() => void installCliFromBanner()}
              >
                {t(installingCliFromBanner ? "renderer.installing" : "renderer.install")}
              </button>
            </>
          )}
        </div>
      ) : null}

      {toast ? (
        <div
          className={[
            "pointer-events-none absolute left-3 right-3 top-[76px] z-30 rounded-md border px-3 py-2 text-sm leading-5 shadow-lg",
            toast.kind === "success"
              ? "border-emerald-200 bg-emerald-50 text-emerald-800 dark:border-emerald-800 dark:bg-emerald-950 dark:text-emerald-200"
              : "border-red-200 bg-red-50 text-red-800 dark:border-red-800 dark:bg-red-950 dark:text-red-200"
          ].join(" ")}
          role="status"
        >
          <div className="pointer-events-auto flex items-start justify-between gap-3">
            <span className="min-w-0 overflow-wrap-anywhere">{toast.message}</span>
            {toast.copyCommand ? (
              <button type="button" className="toast-action" onClick={copyToastCommand}>
                {t("renderer.copy_command")}
              </button>
            ) : null}
            {toast.actionLabel && toast.actionUrl ? (
              <button type="button" className="toast-action" onClick={openToastAction}>
                {toast.actionLabel}
              </button>
            ) : null}
            <button type="button" className="toast-close-button" aria-label={t("renderer.dismiss")} onClick={clearToast}>
              <CloseIcon />
            </button>
          </div>
        </div>
      ) : null}

      <section className={navigation.view === "feedback" ? "min-h-0 flex-1 overflow-hidden" : "min-h-0 flex-1 overflow-y-auto"}>
        {navigation.view === "feedback" ? (
          <FeedbackView
            body={feedbackBody}
            error={feedbackError}
            submitButtonRef={feedbackSubmitButtonRef}
            onBodyChange={(value) => {
              setFeedbackBody(value)
              setFeedbackError(null)
            }}
          />
        ) : navigation.view === "job-detail" ? (
          <JobDetailView
            detail={detailQuery.data}
            error={detailQuery.error}
            fallbackJob={jobs.find((job) => job.id === navigation.jobId)}
            isError={detailQuery.isError}
            isLoading={detailQuery.isLoading}
            checkoutStatusByRepo={checkoutStatusByRepo}
            cliAvailable={cliStatusQuery.data?.available ?? false}
            retryingJobID={retryingJobID}
            pendingApprovals={pendingApprovals}
            onOpenJob={openJob}
            onOpenPullRequest={openPullRequest}
            onOpenChat={openChat}
            onCheckout={(job) => void checkoutJob(job)}
            onApprove={(job) => void approveJob(job)}
            onRetry={(job) => void retryJob(job)}
            onFeedback={openFeedback}
            onRetryLoad={() => void detailQuery.refetch()}
          />
        ) : navigation.view === "notifications" ? (
          <NotificationsView
            error={notificationsQuery.error}
            isError={notificationsQuery.isError}
            isLoading={notificationsQuery.isLoading}
            notifications={notificationsQuery.data?.notifications ?? []}
            onOpenNotification={(notification) => void openNotification(notification)}
            onRetryLoad={() => void notificationsQuery.refetch()}
          />
        ) : isComposeOpen ? (
          <ComposePanel panelRef={composeRef} onCancel={() => setIsComposeOpen(false)} onSuccess={handleComposeSuccess} />
        ) : inboxQuery.isLoading ? (
          <StatusPanel title={t("renderer.loading_inbox")} />
        ) : inboxQuery.isError ? (
          isUnauthorizedError(inboxQuery.error) ? (
            <StatusPanel
              title={t("renderer.signin_refresh")}
              detail={t("renderer.signin_refresh_detail")}
              actionLabel={t("shell.open")}
              onAction={() => void window.syrusDesktop.openSyrusWindow()}
              secondaryActionLabel={t("common.retry")}
              onSecondaryAction={() => void inboxQuery.refetch()}
            />
          ) : (
            <StatusPanel
              title={t("renderer.inbox_load_failed")}
              detail={inboxQuery.error instanceof Error ? inboxQuery.error.message : t("renderer.try_later")}
              actionLabel={t("common.retry")}
              onAction={() => void inboxQuery.refetch()}
            />
          )
        ) : jobs.length === 0 ? (
          <StatusPanel title={t("renderer.empty_inbox")} detail={t("renderer.empty_inbox_detail")} />
        ) : (
          <>
            {localStatus && checkedOutJobId && !checkedOutJobVisible ? <LocalCheckoutStatusLine status={localStatus} /> : null}
            <ul className="job-list">
              {groupJobsByRepository(jobs).map((group) => {
                const isCollapsed = collapsedRepositorySlugs.has(group.repositorySlug)
                const jobsId = `repo-group-${group.repositorySlug.replace(/[^a-zA-Z0-9_-]/g, "-")}`

                return (
                  <li className="job-group" key={group.repositorySlug}>
                    <div className="job-group__header">
                      <button
                        type="button"
                        className="job-group__toggle"
                        aria-label={`${isCollapsed ? "Expand" : "Collapse"} ${group.repositorySlug}`}
                        aria-expanded={!isCollapsed}
                        aria-controls={jobsId}
                        onClick={() => toggleRepositoryGroup(group.repositorySlug)}
                      >
                        <DisclosureIcon collapsed={isCollapsed} />
                      </button>
                      <button
                        type="button"
                        className="job-group__repository"
                        disabled={!group.repositoryId}
                        title={group.repositoryId ? `Open ${group.repositorySlug} in Syrus` : "Repository page unavailable"}
                        onClick={() => openRepository(group.repositoryId)}
                      >
                        {group.repositorySlug}
                      </button>
                      <span className="job-group__count">{group.jobs.length}</span>
                    </div>
                    {isCollapsed ? null : (
                      <ul className="job-group__jobs" id={jobsId}>
                        {groupJobsByEpic(group.jobs).flatMap((entry) => {
                          if (entry.kind === "job") {
                            const job = entry.job
                            return [
                              <JobRow
                                key={`${job.state}-${job.id}`}
                                job={job}
                                checkoutStatus={checkoutStatusByRepo[job.repository_slug]}
                                localStatus={localStatus?.job_id === job.id ? localStatus : undefined}
                                cliAvailable={cliStatusQuery.data?.available ?? false}
                                retrying={retryingJobID === job.id}
                                onOpenDetail={() => openJobDetail(job)}
                                onOpenJob={() => openJob(job)}
                                onOpenPullRequest={() => openPullRequest(job)}
                                onCheckout={() => void checkoutJob(job)}
                                onApprove={() => void approveJob(job)}
                                onRetry={() => void retryJob(job)}
                                approving={pendingApprovals.has(job.id)}
                                optimisticState={pendingApprovals.has(job.id) ? "approved" : undefined}
                              />
                            ]
                          }
                          const epicCollapsed = collapsedEpics.has(entry.epicId)
                          return [
                            <li key={`epic-${entry.epicId}`} className="overflow-hidden">
                              <div className="flex items-center overflow-hidden">
                                <button
                                  type="button"
                                  onClick={() => toggleEpic(entry.epicId)}
                                  aria-expanded={!epicCollapsed}
                                  className="flex min-w-0 flex-1 items-center gap-1 px-3 py-1 text-gray-500 hover:bg-gray-50 dark:text-gray-400 dark:hover:bg-slate-800"
                                >
                                  <DisclosureIcon collapsed={epicCollapsed} />
                                  <span className="min-w-0 flex-1">
                                    <span className="block truncate text-left text-xs font-semibold">EPIC-{entry.epicId}</span>
                                    <span className="block truncate text-left text-[11px] text-gray-400 dark:text-gray-500">{entry.epicTitle}</span>
                                  </span>
                                  <span className="job-group__count">{entry.jobs.length}</span>
                                </button>
                                {epicFullyImplemented(entry.jobs) && (
                                  <button
                                    type="button"
                                    onClick={() => void checkoutEpicComplete(entry.epicId, group.repositorySlug)}
                                    title={`Checkout EPIC-${entry.epicId}`}
                                    aria-label={`Checkout EPIC-${entry.epicId} – fully implemented`}
                                    className="mr-2 grid h-5 w-5 shrink-0 place-items-center rounded border border-slate-200 text-slate-500 hover:border-slate-300 hover:text-terracotta-600 dark:border-slate-700 dark:text-slate-400 dark:hover:border-slate-600 dark:hover:text-terracotta-400"
                                  >
                                    <CheckoutIcon />
                                  </button>
                                )}
                              </div>
                            </li>,
                            ...(!epicCollapsed
                              ? entry.jobs.map((job) => (
                                  <JobRow
                                    key={`${job.state}-${job.id}`}
                                    job={job}
                                    checkoutStatus={checkoutStatusByRepo[job.repository_slug]}
                                    localStatus={localStatus?.job_id === job.id ? localStatus : undefined}
                                    cliAvailable={cliStatusQuery.data?.available ?? false}
                                    retrying={retryingJobID === job.id}
                                    indented
                                    onOpenDetail={() => openJobDetail(job)}
                                    onOpenJob={() => openJob(job)}
                                    onOpenPullRequest={() => openPullRequest(job)}
                                    onCheckout={() => void checkoutJob(job)}
                                    onApprove={() => void approveJob(job)}
                                    onRetry={() => void retryJob(job)}
                                    approving={pendingApprovals.has(job.id)}
                                    optimisticState={pendingApprovals.has(job.id) ? "approved" : undefined}
                                  />
                                ))
                              : [])
                          ]
                        })}
                      </ul>
                    )}
                  </li>
                )
              })}
            </ul>
          </>
        )}
      </section>

      {isAdmin ? (
        <AdminControlsFooter
          controls={adminControlsQuery.data}
          disabled={adminControlsQuery.isLoading || adminControlsQuery.isFetching}
          onError={showErrorToast}
          onRefresh={() => void adminControlsQuery.refetch()}
        />
      ) : null}
      <TrayActionsBar />
    </main>
  )
}

// The syrus CLI is batteries-included: the app installs it silently at
// launch and re-installs whenever an app update ships a newer binary
// (docs/install-experience-spec.md I1/I2), signed in via this app's
// credentials. This section is the status readout plus two escape
// hatches: Reinstall (the rare case the silent install failed) and the
// Claude Code skill (the one opt-in piece — it writes into ~/.claude).
export function CliInstallSection() {
  const [status, setStatus] = useState<"checking" | "installed" | "missing">("checking")
  const [bundleMissing, setBundleMissing] = useState(false)
  const [result, setResult] = useState<SyrusCliInstallResult | null>(null)
  const [installing, setInstalling] = useState(false)

  useEffect(() => {
    let cancelled = false
    window.syrusDesktop
      .syrusCliStatus()
      .then(({ available, bundledAvailable }) => {
        if (!cancelled) {
          setStatus(available ? "installed" : "missing")
          setBundleMissing(bundledAvailable === false)
        }
      })
      .catch(() => {
        if (!cancelled) setStatus("missing")
      })
    return () => {
      cancelled = true
    }
  }, [])

  const install = async (options?: { withSkill?: boolean }) => {
    setInstalling(true)
    try {
      const outcome = await window.syrusDesktop.installSyrusCli(options)
      setResult(outcome)
      if (outcome.installed) setStatus("installed")
    } finally {
      setInstalling(false)
    }
  }

  return (
    <div className="settings-section settings-section--flush" data-testid="cli-install">
      <div className="shortcut-row">
        <div className="shortcut-details">
          <span className="shortcut-pill">syrus CLI</span>
          {status === "checking" ? (
            <span className="status-line">{t("renderer.checking")}</span>
          ) : status === "installed" ? (
            <span className="form-success">{t("renderer.cli_installed_current")}</span>
          ) : bundleMissing ? (
            <span className="status-line">{t("renderer.cli_bundle_missing")}</span>
          ) : (
            <span className="status-line">{t("renderer.cli_not_installed")}</span>
          )}
        </div>
        {status === "missing" ? (
          <button className="primary-button" disabled={installing || bundleMissing} onClick={() => void install()} type="button">
            {t(installing ? "renderer.installing" : "renderer.reinstall_cli")}
          </button>
        ) : (
          <button
            className="secondary-button"
            disabled={installing || status === "checking"}
            onClick={() => void install({ withSkill: true })}
            title={t("renderer.skill_install_title")}
            type="button"
          >
            {t(installing ? "renderer.installing" : "renderer.add_skill")}
          </button>
        )}
      </div>
      {result?.error ? <p className="form-error">{result.error}</p> : null}
      {result?.installed ? (
        <p className="status-line">
          {t("renderer.installed_to", { target: result.target })}
          {result.signedIn ? ` ${t("renderer.already_signed_in")}` : ""}.{result.skillInstalled ? ` ${t("renderer.skill_added")}` : null}
          {result.skillError ? ` ${t("renderer.skill_failed", { error: result.skillError })}` : null}
          {!result.onPath ? (
            window.syrusDesktop?.platform === "win32" ? (
              <>
                {" "}
                {t("renderer.open_new_terminal")} <code>syrus</code>.
              </>
            ) : (
              <>
                {" "}
                {t("renderer.add_to_path")} <code>export PATH="$HOME/.local/bin:$PATH"</code>
              </>
            )
          ) : null}
        </p>
      ) : null}
    </div>
  )
}

// The right-click context menu's essentials, reachable from the left-click
// popover too: open the app window, Preferences, Quit.
export function TrayActionsBar() {
  return (
    <footer className="border-t border-slate-200 bg-white/95 px-3 py-1.5 dark:border-slate-800 dark:bg-slate-900/95" data-testid="tray-actions">
      <div className="flex items-center justify-between text-[11px] font-medium text-slate-500 dark:text-slate-400">
        <button
          className="rounded px-1.5 py-1 hover:bg-slate-100 hover:text-slate-800 dark:hover:bg-slate-800 dark:hover:text-slate-100"
          onClick={() => void window.syrusDesktop.openSyrusWindow()}
          type="button"
        >
          {t("shell.open")}
        </button>
        <div className="flex items-center gap-1">
          <button
            className="rounded px-1.5 py-1 hover:bg-slate-100 hover:text-slate-800 dark:hover:bg-slate-800 dark:hover:text-slate-100"
            onClick={() => void window.syrusDesktop.showPreferences()}
            type="button"
          >
            {t("shell.preferences")}
          </button>
          <button
            className="rounded px-1.5 py-1 hover:bg-slate-100 hover:text-slate-800 dark:hover:bg-slate-800 dark:hover:text-slate-100"
            onClick={() => void window.syrusDesktop.quitApp()}
            type="button"
          >
            {t("common.quit")}
          </button>
        </div>
      </div>
    </footer>
  )
}

function NotificationsView({
  error,
  isError,
  isLoading,
  notifications,
  onOpenNotification,
  onRetryLoad
}: {
  error: unknown
  isError: boolean
  isLoading: boolean
  notifications: SyrusNotificationRecord[]
  onOpenNotification: (notification: SyrusNotificationRecord) => void
  onRetryLoad: () => void
}) {
  if (isLoading) {
    return <StatusPanel title={t("renderer.loading_notifications")} />
  }

  if (isError) {
    return (
      <StatusPanel
        title={t("repo_picker.error")}
        detail={error instanceof Error ? error.message : t("renderer.try_later")}
        actionLabel={t("common.retry")}
        onAction={onRetryLoad}
      />
    )
  }

  if (notifications.length === 0) {
    return <StatusPanel title={t("renderer.no_notifications")} />
  }

  return (
    <ul className="notification-list">
      {notifications.map((notification) => (
        <NotificationRow key={notification.id} notification={notification} onOpen={() => onOpenNotification(notification)} />
      ))}
    </ul>
  )
}

function NotificationRow({ notification, onOpen }: { notification: SyrusNotificationRecord; onOpen: () => void }) {
  const read = Boolean(notification.read_at)

  return (
    <li>
      <button type="button" className={["notification-row", read ? "" : "notification-row--unread"].filter(Boolean).join(" ")} onClick={onOpen}>
        <span className={`notification-kind ${notificationKindIconClass(notification.kind)}`} aria-hidden="true">
          <span className="notification-kind__dot" />
        </span>
        <span className="notification-row__content">
          <span className={["notification-row__body", read ? "notification-row__body--read" : "notification-row__body--unread"].join(" ")}>
            {notification.body}
          </span>
          <span className="notification-row__time">{relativeTimestamp(notification.created_at)}</span>
        </span>
      </button>
    </li>
  )
}

function InlineMarkdown({ text }: { text: string }) {
  const parts: React.ReactNode[] = []
  let remaining = text
  let key = 0

  while (remaining.length > 0) {
    const codeStart = remaining.indexOf("`")
    if (codeStart === -1) {
      parts.push(remaining)
      break
    }

    if (codeStart > 0) {
      parts.push(remaining.slice(0, codeStart))
    }

    const codeEnd = remaining.indexOf("`", codeStart + 1)
    if (codeEnd === -1) {
      parts.push(remaining.slice(codeStart))
      break
    }

    parts.push(<code key={key++}>{remaining.slice(codeStart + 1, codeEnd)}</code>)
    remaining = remaining.slice(codeEnd + 1)
  }

  return <>{parts}</>
}

function JobDetailView({
  detail,
  fallbackJob,
  error,
  isError,
  isLoading,
  checkoutStatusByRepo,
  cliAvailable,
  retryingJobID,
  pendingApprovals,
  onOpenJob,
  onOpenPullRequest,
  onOpenChat,
  onCheckout,
  onApprove,
  onRetry,
  onFeedback,
  onRetryLoad
}: {
  detail?: SyrusJobDetail
  fallbackJob?: SyrusJobItem
  error: unknown
  isError: boolean
  isLoading: boolean
  checkoutStatusByRepo: CheckoutStatusByRepo
  cliAvailable: boolean
  retryingJobID: number | null
  pendingApprovals: Set<number>
  onOpenJob: (job: SyrusJobItem) => void
  onOpenPullRequest: (job: SyrusJobItem) => void
  onOpenChat: (originChat: SyrusJobOriginChat) => void
  onCheckout: (job: SyrusJobItem) => void
  onApprove: (job: SyrusJobItem) => void
  onRetry: (job: SyrusJobItem) => void
  onFeedback: (job: SyrusJobItem) => void
  onRetryLoad: () => void
}) {
  const [copyState, setCopyState] = useState<"idle" | "success" | "error">("idle")
  const [activeTab, setActiveTab] = useState<JobDetailTab>("summary")
  const initializedTabJobIdRef = useRef<number | null>(null)
  const job = detail?.job ?? fallbackJob

  useEffect(() => {
    if (copyState === "idle") {
      return
    }

    const timeout = window.setTimeout(() => setCopyState("idle"), 900)
    return () => window.clearTimeout(timeout)
  }, [copyState])

  useEffect(() => {
    if (!job || !detail || detail.job.id !== job.id || initializedTabJobIdRef.current === job.id) {
      return
    }

    setActiveTab(detail && !detail.summary ? "test-plan" : "summary")
    initializedTabJobIdRef.current = job.id
  }, [job, detail])

  if (!job && isLoading) {
    return <StatusPanel title={t("renderer.loading_job")} />
  }

  if (!job && isError) {
    return (
      <StatusPanel
        title={t("renderer.could_not_load_job")}
        detail={error instanceof Error ? error.message : t("renderer.try_later")}
        actionLabel={t("common.retry")}
        onAction={onRetryLoad}
      />
    )
  }

  if (!job) {
    return <StatusPanel title={t("renderer.job_unavailable")} />
  }

  const command = `syrus checkout JOB-${job.id}`
  const summary = detail?.summary ?? null
  const testPlan = detail?.test_plan ?? null
  const originChat = detail?.origin_chat ?? null
  const feedbackHistory = detail?.feedback_history ?? []
  const displayState = pendingApprovals.has(job.id) ? "approved" : job.state

  const copyCommand = async () => {
    try {
      await window.syrusDesktop.copyText(command)
      setCopyState("success")
    } catch {
      setCopyState("error")
    }
  }

  return (
    <article className="job-detail">
      <section className="job-detail__summary" aria-label={`JOB-${job.id}`}>
        <div className="min-w-0">
          <div className="job-title-tooltip" data-tooltip={jobTitle(job)}>
            <h1 className="job-detail__title" title={jobTitle(job)}>
              {jobTitle(job)}
            </h1>
          </div>
          <p className="job-detail__meta">{job.repository_slug}</p>
        </div>
        <StatusPill state={displayState} />
      </section>

      <div className="job-detail__tabs" role="tablist" aria-label={t("renderer.actions")}>
        <button
          type="button"
          className={["job-detail__tab", activeTab === "summary" ? "job-detail__tab--active" : ""].join(" ")}
          role="tab"
          aria-selected={activeTab === "summary"}
          onClick={() => setActiveTab("summary")}
        >
          {t("renderer.summary")}
        </button>
        <button
          type="button"
          className={["job-detail__tab", activeTab === "test-plan" ? "job-detail__tab--active" : ""].join(" ")}
          role="tab"
          aria-selected={activeTab === "test-plan"}
          onClick={() => setActiveTab("test-plan")}
        >
          {t("renderer.test_plan")}
        </button>
        <button
          type="button"
          className={["job-detail__tab", activeTab === "feedback" ? "job-detail__tab--active" : ""].join(" ")}
          role="tab"
          aria-selected={activeTab === "feedback"}
          onClick={() => setActiveTab("feedback")}
        >
          {t("renderer.feedback")}
        </button>
      </div>

      <section
        className="job-detail__tab-content"
        aria-label={activeTab === "summary" ? t("renderer.summary") : activeTab === "test-plan" ? t("renderer.test_plan") : t("renderer.feedback")}
      >
        {activeTab === "summary" ? (
          summary ? (
            <BlockMarkdown text={summary.text} />
          ) : (
            <p className="job-detail__placeholder">{t(isLoading ? "renderer.loading_summary" : "renderer.no_summary")}</p>
          )
        ) : null}

        {activeTab === "test-plan" ? (
          <div className="job-detail__section">
            <div className="checkout-command">
              <code>{command}</code>
              <button
                type="button"
                className="icon-button"
                title={t(copyState === "success" ? "renderer.copied" : copyState === "error" ? "renderer.copy_failed" : "renderer.copy_checkout")}
                aria-label={t("renderer.copy_checkout")}
                onClick={() => void copyCommand()}
              >
                <CopyIcon className="h-4 w-4" />
              </button>
            </div>

            {testPlan ? (
              <div className="test-plan">
                <ul className="test-plan__steps">
                  {testPlan.steps.map((step, index) => (
                    <li className="test-plan__step" key={`${index}-${step}`}>
                      <span className="test-plan__checkbox" aria-hidden="true" />
                      <span>
                        <InlineMarkdown text={step} />
                      </span>
                    </li>
                  ))}
                </ul>
                {testPlan.notes ? <p className="test-plan__notes">{testPlan.notes}</p> : null}
              </div>
            ) : (
              <p className="job-detail__placeholder">{t(isLoading ? "renderer.loading_test_plan" : "renderer.no_test_plan")}</p>
            )}
          </div>
        ) : null}

        {activeTab === "feedback" ? (
          feedbackHistory.length > 0 ? (
            <ol className="feedback-history">
              {feedbackHistory.map((item, index) => (
                <li className="feedback-history__item" key={`${item.created_at}-${index}`}>
                  <span className="feedback-history__time">{relativeTimestamp(item.created_at)}</span>
                  <BlockMarkdown text={item.body} />
                </li>
              ))}
            </ol>
          ) : (
            <p className="job-detail__placeholder">{t("renderer.no_feedback")}</p>
          )
        ) : null}
      </section>

      <section className="job-detail__actions" aria-label={t("renderer.actions")}>
        <JobActionButtons
          job={job}
          checkoutStatus={checkoutStatusByRepo[job.repository_slug]}
          cliAvailable={cliAvailable}
          retrying={retryingJobID === job.id}
          approving={pendingApprovals.has(job.id)}
          onOpenJob={() => onOpenJob(job)}
          onOpenPullRequest={() => onOpenPullRequest(job)}
          onOpenChat={originChat ? () => onOpenChat(originChat) : undefined}
          onCheckout={() => onCheckout(job)}
          onApprove={() => onApprove(job)}
          onRetry={() => onRetry(job)}
          onFeedback={() => onFeedback(job)}
        />
      </section>
    </article>
  )
}

function FeedbackView({
  body,
  error,
  submitButtonRef,
  onBodyChange
}: {
  body: string
  error: string | null
  submitButtonRef: RefObject<HTMLButtonElement | null>
  onBodyChange: (value: string) => void
}) {
  return (
    <form className="feedback-form" aria-label={t("renderer.job_feedback")}>
      <textarea
        className="feedback-textarea"
        value={body}
        placeholder={t("renderer.feedback_placeholder")}
        onChange={(event) => onBodyChange(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === "Tab" && !event.shiftKey) {
            event.preventDefault()
            submitButtonRef.current?.focus()
          }
        }}
      />
      {error ? (
        <p className="feedback-error" role="alert">
          {error}
        </p>
      ) : null}
    </form>
  )
}

function JobActionButtons({
  job,
  checkoutStatus,
  cliAvailable,
  retrying,
  approving,
  onOpenJob,
  onOpenPullRequest,
  onOpenChat,
  onCheckout,
  onApprove,
  onRetry,
  onFeedback
}: {
  job: SyrusJobItem
  checkoutStatus?: SyrusCheckoutAvailability
  cliAvailable: boolean
  retrying: boolean
  approving: boolean
  onOpenJob: () => void
  onOpenPullRequest: () => void
  onOpenChat?: () => void
  onCheckout: () => void
  onApprove: () => void
  onRetry: () => void
  onFeedback: () => void
}) {
  const isFailed = job.state === "failed"
  const isImplemented = job.state === "implemented"
  const checkoutEnabled = cliAvailable && Boolean(checkoutStatus?.localPath)
  const checkoutTitle = !cliAvailable
    ? t("renderer.cli_install_required")
    : checkoutStatus?.localPath
      ? t("renderer.checkout_in", { path: checkoutStatus.localPath })
      : t("renderer.configure_projects_root")

  return (
    <div className="detail-actions">
      {isFailed ? (
        <button type="button" className="detail-action-button" disabled={retrying} onClick={onRetry}>
          {retrying ? t("common.retry") : t("common.retry")}
        </button>
      ) : null}
      {isImplemented ? (
        <button type="button" className="detail-action-button" disabled={approving} onClick={onApprove}>
          {approving ? t("renderer.approving") : t("renderer.approve_landing")}
        </button>
      ) : null}
      {isImplemented || isFailed ? (
        <button type="button" className="detail-action-button" onClick={onFeedback}>
          {t("renderer.give_feedback")}
        </button>
      ) : null}
      <button type="button" className="detail-action-button" onClick={onOpenJob}>
        <ExternalIcon />
        <span>{t("renderer.open_syrus")}</span>
      </button>
      {onOpenChat ? (
        <button type="button" className="detail-action-button" onClick={onOpenChat}>
          <ChatIcon />
          <span>{t("renderer.view_chat")}</span>
        </button>
      ) : null}
      <button type="button" className="detail-action-button" disabled={!job.pr_url} onClick={onOpenPullRequest}>
        <GitPullRequestIcon />
        <span>{job.pr_url ? t("renderer.open_pr") : t("renderer.no_pr")}</span>
      </button>
      <button type="button" className="detail-action-button" disabled={!checkoutEnabled} title={checkoutTitle} onClick={onCheckout}>
        <TerminalIcon />
        <span>{t("renderer.checkout")}</span>
      </button>
    </div>
  )
}

function AdminControlsFooter({
  controls,
  disabled,
  onError,
  onRefresh
}: {
  controls?: SyrusAdminControls
  disabled: boolean
  onError: (message: string) => void
  onRefresh: () => void
}) {
  const [pendingControl, setPendingControl] = useState<SyrusAdminControl | null>(null)

  const toggle = async (control: SyrusAdminControl, pause: boolean) => {
    setPendingControl(control)

    try {
      const result = await window.syrusDesktop.toggleAdminControl(control, pause)
      if (!result.cancelled) {
        onRefresh()
      }
    } catch (error) {
      onError(error instanceof Error ? error.message : t("renderer.admin_update_failed"))
    } finally {
      setPendingControl(null)
    }
  }

  return (
    <footer className="border-t border-slate-200 bg-white/95 px-4 py-2 dark:border-slate-800 dark:bg-slate-900/95">
      <div className="flex items-center justify-between gap-3">
        <p className="text-[11px] font-semibold uppercase leading-4 text-slate-400 dark:text-slate-500">{t("renderer.admin")}</p>
        <div className="flex min-w-0 items-center gap-2">
          <AdminControlToggle
            disabled={disabled || pendingControl !== null}
            isPending={pendingControl === "polling"}
            label={t("renderer.polling")}
            paused={controls?.polling_paused}
            onToggle={() => void toggle("polling", controls?.polling_paused !== true)}
          />
          <AdminControlToggle
            disabled={disabled || pendingControl !== null}
            isPending={pendingControl === "runs"}
            label={t("renderer.runs")}
            paused={controls?.runs_paused}
            onToggle={() => void toggle("runs", controls?.runs_paused !== true)}
          />
        </div>
      </div>
    </footer>
  )
}

function AdminControlToggle({
  label,
  paused,
  disabled,
  isPending,
  onToggle
}: {
  label: string
  paused?: boolean
  disabled: boolean
  isPending: boolean
  onToggle: () => void
}) {
  const isPaused = paused === true
  const isUnknown = paused == null

  return (
    <button
      type="button"
      className={["admin-toggle", isPaused ? "admin-toggle--paused" : "admin-toggle--running"].join(" ")}
      disabled={disabled || isUnknown}
      onClick={onToggle}
      title={isUnknown ? t("renderer.status_loading", { label }) : t(isPaused ? "renderer.resume_label" : "renderer.pause_label", { label })}
    >
      <span>{label}</span>
      <span className="admin-toggle__state">
        {t(isPending ? "renderer.saving" : isUnknown ? "renderer.loading" : isPaused ? "renderer.paused" : "renderer.running")}
      </span>
    </button>
  )
}

function StatusPanel({
  title,
  detail,
  actionLabel,
  onAction,
  secondaryActionLabel,
  onSecondaryAction
}: {
  title: string
  detail?: string
  actionLabel?: string
  onAction?: () => void
  secondaryActionLabel?: string
  onSecondaryAction?: () => void
}) {
  return (
    <div className="grid min-h-[360px] place-items-center px-6 text-center">
      <div className="max-w-64">
        <p className="text-sm font-semibold text-slate-800 dark:text-slate-200">{title}</p>
        {detail ? <p className="mt-2 text-sm leading-5 text-slate-500 dark:text-slate-400">{detail}</p> : null}
        {actionLabel && onAction ? (
          <div className="mt-4 flex items-center justify-center gap-2">
            <button
              type="button"
              className="rounded-md border border-slate-300 px-3 py-1.5 text-sm font-semibold text-slate-700 hover:bg-white dark:border-slate-600 dark:text-slate-300 dark:hover:bg-slate-800"
              onClick={onAction}
            >
              {actionLabel}
            </button>
            {secondaryActionLabel && onSecondaryAction ? (
              <button
                type="button"
                className="rounded-md px-3 py-1.5 text-sm font-medium text-slate-500 hover:text-slate-700 dark:text-slate-400 dark:hover:text-slate-200"
                onClick={onSecondaryAction}
              >
                {secondaryActionLabel}
              </button>
            ) : null}
          </div>
        ) : null}
      </div>
    </div>
  )
}

const localStatusWarningTitle = (status: SyrusLocalStatus) =>
  `Branch is ${status.behind} commit(s) behind remote. Run syrus checkout JOB-${status.job_id} to update.`

function LocalCheckoutStatusLine({ status }: { status: SyrusLocalStatus }) {
  return (
    <div className="local-checkout-status">
      <span>
        {t("renderer.checked_out")}: JOB-{status.job_id} ({status.branch})
      </span>
      {status.behind > 0 ? (
        <span className="local-checkout-status__warning" title={localStatusWarningTitle(status)}>
          <WarningIcon className="h-3.5 w-3.5" />
          <span>{t("renderer.behind", { count: status.behind })}</span>
        </span>
      ) : null}
    </div>
  )
}

function LocalCheckoutBadge({ status }: { status: SyrusLocalStatus }) {
  return (
    <>
      <span className="local-checkout-badge">{t("renderer.local")}</span>
      {status.behind > 0 ? (
        <span className="local-checkout-warning" title={localStatusWarningTitle(status)} aria-label={localStatusWarningTitle(status)}>
          <WarningIcon className="h-3.5 w-3.5" />
        </span>
      ) : null}
    </>
  )
}

function JobRow({
  job,
  checkoutStatus,
  localStatus,
  cliAvailable,
  retrying,
  indented = false,
  onOpenDetail,
  onOpenJob,
  onOpenPullRequest,
  onCheckout,
  onApprove,
  onRetry,
  approving,
  optimisticState
}: {
  job: SyrusJobItem
  checkoutStatus?: SyrusCheckoutAvailability
  localStatus?: SyrusLocalStatus
  cliAvailable: boolean
  retrying: boolean
  indented?: boolean
  onOpenDetail: () => void
  onOpenJob: () => void
  onOpenPullRequest: () => void
  onCheckout: () => void
  onApprove: () => void
  onRetry: () => void
  approving: boolean
  optimisticState?: string
}) {
  const [isMenuOpen, setIsMenuOpen] = useState(false)
  const [menuOpensUpward, setMenuOpensUpward] = useState(false)
  const [copyState, setCopyState] = useState<"idle" | "success" | "error">("idle")
  const menuRef = useRef<HTMLDivElement>(null)
  const menuButtonRef = useRef<HTMLButtonElement>(null)
  const displayState = optimisticState ?? job.state
  const isFailed = displayState === "failed"
  const isImplemented = job.state === "implemented"
  const checkoutEnabled = cliAvailable && Boolean(checkoutStatus?.localPath)
  const checkoutTitle = !cliAvailable
    ? t("renderer.cli_install_required")
    : checkoutStatus?.localPath
      ? t("renderer.checkout_in", { path: checkoutStatus.localPath })
      : t("renderer.configure_projects_root")

  useEffect(() => {
    if (!isMenuOpen) {
      return
    }

    const closeOnOutsideClick = (event: MouseEvent) => {
      if (!menuRef.current?.contains(event.target as Node)) {
        setIsMenuOpen(false)
      }
    }

    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        setIsMenuOpen(false)
      }
    }

    document.addEventListener("mousedown", closeOnOutsideClick)
    document.addEventListener("keydown", closeOnEscape)
    return () => {
      document.removeEventListener("mousedown", closeOnOutsideClick)
      document.removeEventListener("keydown", closeOnEscape)
    }
  }, [isMenuOpen])

  useEffect(() => {
    if (copyState === "idle") {
      return
    }

    const timeout = window.setTimeout(() => setCopyState("idle"), 900)
    return () => window.clearTimeout(timeout)
  }, [copyState])

  const runAction = (action: () => void) => {
    setIsMenuOpen(false)
    action()
  }

  const openMenu = () => {
    if (menuButtonRef.current) {
      const rect = menuButtonRef.current.getBoundingClientRect()
      setMenuOpensUpward(window.innerHeight - rect.bottom < 180)
    }
    setIsMenuOpen(true)
  }

  const showCopyFeedback = (nextCopyState: "success" | "error") => {
    setCopyState("idle")
    window.requestAnimationFrame(() => setCopyState(nextCopyState))
  }

  const copySlug = async () => {
    try {
      await window.syrusDesktop.copyText(`JOB-${job.id}`)
      showCopyFeedback("success")
    } catch {
      showCopyFeedback("error")
    }
  }

  const copyIconClassName = [
    "job-row__copy-icon",
    copyState === "success" ? "job-row__copy-icon--success" : "",
    copyState === "error" ? "job-row__copy-icon--error" : ""
  ]
    .filter(Boolean)
    .join(" ")

  return (
    <li
      className={["job-row", localStatus ? "job-row--local" : "", indented ? "pl-4" : ""].filter(Boolean).join(" ")}
      onClick={(event) => {
        if ((event.target as HTMLElement).closest("button")) {
          return
        }

        onOpenDetail()
      }}
    >
      <div className="job-row__content">
        <span className="job-title-tooltip" data-tooltip={jobTitle(job)}>
          <button type="button" className="job-row__title" title={jobTitle(job)} onClick={onOpenDetail}>
            {jobTitle(job)}
          </button>
        </span>
        <span className="job-row__meta">
          <button
            type="button"
            className="job-row__slug"
            aria-label={`Copy JOB-${job.id} to clipboard`}
            title={copyState === "success" ? "Copied" : copyState === "error" ? `Could not copy JOB-${job.id}` : `Copy JOB-${job.id}`}
            onClick={() => void copySlug()}
          >
            <span>JOB-{job.id}</span>
            <CopyIcon className={copyIconClassName} />
          </button>
          {job.pr_number ? (
            <button
              type="button"
              className="job-row__meta-link"
              disabled={!job.pr_url}
              onClick={onOpenPullRequest}
              title={job.pr_url ? `Open PR #${job.pr_number} on GitHub` : "No PR URL available"}
            >
              PR #{job.pr_number}
            </button>
          ) : null}
          <StatusPill state={displayState} className="job-row__state" />
          {localStatus ? <LocalCheckoutBadge status={localStatus} /> : null}
        </span>
      </div>

      <div className="job-row__actions" ref={menuRef}>
        {isFailed ? (
          <button
            type="button"
            className="row-primary-action"
            title={t("renderer.retry_job")}
            aria-label={t("renderer.retry_ref", { ref: `JOB-${job.id}` })}
            disabled={retrying}
            onClick={onRetry}
          >
            {retrying ? t("common.retry") : t("common.retry")}
          </button>
        ) : null}
        <button
          type="button"
          className="icon-button"
          ref={menuButtonRef}
          title={t("renderer.job_actions")}
          aria-label={t("renderer.open_actions", { ref: `JOB-${job.id}` })}
          aria-expanded={isMenuOpen}
          aria-haspopup="menu"
          onClick={() => {
            if (isMenuOpen) {
              setIsMenuOpen(false)
            } else {
              openMenu()
            }
          }}
        >
          <MoreIcon />
        </button>
        {isMenuOpen ? (
          <div className={`desktop-menu${menuOpensUpward ? " desktop-menu--upward" : ""}`} role="menu">
            {isImplemented ? (
              <MenuAction
                disabled={approving}
                label={approving ? t("renderer.approving") : t("renderer.approve_landing")}
                icon={<CheckIcon />}
                onSelect={() => runAction(onApprove)}
              />
            ) : null}
            <MenuAction label={t("renderer.open_syrus")} icon={<ExternalIcon />} onSelect={() => runAction(onOpenJob)} />
            <MenuAction
              disabled={!job.pr_url}
              label={t(job.pr_url ? "renderer.open_pull_request" : "renderer.no_pull_request")}
              icon={<GitPullRequestIcon />}
              onSelect={() => runAction(onOpenPullRequest)}
            />
            <MenuAction
              disabled={!checkoutEnabled}
              label={t("renderer.checkout")}
              icon={<TerminalIcon />}
              title={checkoutTitle}
              onSelect={() => runAction(onCheckout)}
            />
          </div>
        ) : null}
      </div>
    </li>
  )
}

function MenuAction({
  label,
  icon,
  disabled = false,
  title,
  onSelect
}: {
  label: string
  icon: JSX.Element
  disabled?: boolean
  title?: string
  onSelect: () => void
}) {
  return (
    <button className="desktop-menu__item" disabled={disabled} onClick={onSelect} role="menuitem" title={title} type="button">
      {icon}
      <span>{label}</span>
    </button>
  )
}

function ComposePanel({
  panelRef,
  onCancel,
  onSuccess
}: {
  panelRef?: RefObject<HTMLElement>
  onCancel: () => void
  onSuccess: (result: SyrusCreateJobResponse, repoSlug: string) => void
}) {
  const [repoSlug, setRepoSlug] = useState("")
  const [prompt, setPrompt] = useState("")
  const [error, setError] = useState("")
  const [isSubmitting, setIsSubmitting] = useState(false)
  const promptRef = useRef<HTMLTextAreaElement>(null)
  const repositoriesQuery = useQuery({
    queryKey: ["repositories"],
    queryFn: () => window.syrusDesktop.fetchRepositories()
  })
  const repositories = repositoriesQuery.data ?? []
  const selectedRepository = repositories.find((repository) => repository.slug === repoSlug) ?? null

  useEffect(() => {
    window.requestAnimationFrame(() => promptRef.current?.focus())
  }, [])

  const resetAndCancel = () => {
    setPrompt("")
    setRepoSlug("")
    setError("")
    onCancel()
  }

  const submitJob = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault()
    setError("")

    const trimmedPrompt = prompt.trim()
    if (!selectedRepository) {
      setError(t("renderer.choose_repository"))
      return
    }

    if (trimmedPrompt === "") {
      setError(t("renderer.prompt_blank"))
      return
    }

    setIsSubmitting(true)
    try {
      const result = await window.syrusDesktop.createDirectJob({
        repositoryId: selectedRepository.id,
        prompt: trimmedPrompt
      })
      setPrompt("")
      setRepoSlug("")
      onSuccess(result, selectedRepository.slug)
    } catch (submitError) {
      setError(submitError instanceof Error ? submitError.message : t("renderer.create_failed"))
    } finally {
      setIsSubmitting(false)
    }
  }

  return (
    <section className="compose-panel" aria-label={t("renderer.compose_direct_job")} ref={panelRef}>
      <form className="compose-form" onSubmit={submitJob}>
        <label className="compose-field">
          <span>{t("renderer.prompt")}</span>
          <textarea
            className="compose-prompt"
            disabled={isSubmitting}
            onChange={(event) => setPrompt(event.target.value)}
            placeholder={t("renderer.describe_job")}
            ref={promptRef}
            required
            rows={5}
            value={prompt}
          />
        </label>

        <label className="compose-field">
          <span>{t("renderer.repository")}</span>
          <RepoPicker value={repoSlug} onChange={setRepoSlug} disabled={isSubmitting} />
        </label>

        {repositoriesQuery.isError ? <p className="form-error">{t("repo_picker.error")}</p> : null}
        {error ? <p className="form-error">{error}</p> : null}

        <div className="form-actions form-actions--end">
          <button type="button" className="secondary-button" disabled={isSubmitting} onClick={resetAndCancel}>
            {t("common.cancel")}
          </button>
          <button type="submit" className="primary-button" disabled={isSubmitting || repositoriesQuery.isLoading}>
            {isSubmitting ? t("renderer.sending") : t("renderer.submit")}
          </button>
        </div>
      </form>
    </section>
  )
}

function ComposeView({ instanceUrl }: { instanceUrl: string }) {
  const [toast, setToast] = useState<ToastState | null>(null)

  const handleSuccess = (result: SyrusCreateJobResponse, repoSlug: string) => {
    setToast({
      kind: "success",
      message: t("renderer.job_queued", { repository: repoSlug }),
      actionLabel: t("renderer.open_syrus"),
      actionUrl: `${normalizeInstanceUrl(instanceUrl)}${result.redirect_to}`
    })
  }

  return (
    <main className="flex h-screen min-h-screen flex-col bg-slate-50 text-slate-950 dark:bg-slate-950 dark:text-slate-100">
      <header className="border-b border-slate-200 bg-white px-4 py-3 dark:border-slate-800 dark:bg-slate-900">
        <HeaderBrand title={t("renderer.new_job")} instanceUrl={instanceUrl} />
      </header>

      {toast ? (
        <div
          className="mx-3 mt-3 rounded-md border border-emerald-200 bg-emerald-50 px-3 py-2 text-sm leading-5 text-emerald-800 dark:border-emerald-800 dark:bg-emerald-950 dark:text-emerald-200"
          role="status"
        >
          <div className="flex items-start justify-between gap-3">
            <span className="min-w-0 overflow-wrap-anywhere">{toast.message}</span>
            {toast.actionLabel && toast.actionUrl ? (
              <button type="button" className="toast-action" onClick={() => window.syrusDesktop.openInSyrus(toast.actionUrl!)}>
                {toast.actionLabel}
              </button>
            ) : null}
          </div>
        </div>
      ) : null}

      <section className="min-h-0 flex-1 overflow-y-auto">
        <ComposePanel onCancel={() => setToast(null)} onSuccess={handleSuccess} />
      </section>
    </main>
  )
}

export function App() {
  const queryClient = useQueryClient()
  const view = new URLSearchParams(window.location.search).get("view")
  const isPreferencesView = view === "preferences"
  const isComposeView = view === "compose"
  const [authState, setAuthState] = useState<AuthState>("loading")
  const [url, setUrl] = useState("")
  const [token, setToken] = useState("")
  const [tokenVisible, setTokenVisible] = useState(false)
  const [error, setError] = useState("")
  const [isSaving, setIsSaving] = useState(false)
  const [preferencesTab, setPreferencesTab] = useState<PreferencesTab>("account")
  const [localProjectsRoot, setLocalProjectsRoot] = useState("")
  const [repoPathDrafts, setRepoPathDrafts] = useState<RepoPathDraft[]>([])
  const [settingsError, setSettingsError] = useState("")
  const [settingsSaved, setSettingsSaved] = useState(false)
  const [isSavingSettings, setIsSavingSettings] = useState(false)
  const [globalHotkey, setGlobalHotkey] = useState("")
  const [hotkeyDraft, setHotkeyDraft] = useState("")
  const [hotkeyStatus, setHotkeyStatus] = useState("")
  const [hotkeyError, setHotkeyError] = useState("")
  const [isRecordingHotkey, setIsRecordingHotkey] = useState(false)
  const [isSavingHotkey, setIsSavingHotkey] = useState(false)
  const [appVersion, setAppVersion] = useState("")
  const hotkeyRecorderRef = useRef<HTMLDivElement | null>(null)

  useEffect(() => {
    window.syrusDesktop
      .getAppVersion()
      .then(setAppVersion)
      .catch(() => {})
  }, [])

  useEffect(() => {
    let isMounted = true
    let credentialsChanged = false

    Promise.all([
      window.syrusDesktop.getCredentials(),
      window.syrusDesktop.getDesktopSettings(),
      window.syrusDesktop.getGlobalHotkey(),
      window.syrusDesktop.getServerUrl().catch(() => "")
    ])
      .then(([credentials, desktopSettings, savedGlobalHotkey, serverUrl]) => {
        if (!isMounted) {
          return
        }

        setLocalProjectsRoot(desktopSettings.localProjectsRoot)
        setGlobalHotkey(savedGlobalHotkey)
        setHotkeyDraft(savedGlobalHotkey)
        setRepoPathDrafts(
          Object.entries(desktopSettings.localRepoPaths).map(([repoSlug, localPath]) => ({
            id: `${repoSlug}-${localPath}`,
            repoSlug,
            localPath
          }))
        )

        if (credentialsChanged) {
          return
        }

        if (credentials) {
          setUrl(credentials.url)
          setToken(credentials.token)
          setAuthState(isPreferencesView ? "setup" : "authenticated")
        } else {
          // The tray isn't connected yet, but onboarding already knows which
          // instance this app talks to — prefill it so setup is token-only.
          if (serverUrl) {
            setUrl(serverUrl)
          }
          setAuthState("setup")
        }
      })
      .catch(() => {
        if (isMounted && !credentialsChanged) {
          setAuthState("setup")
        }
      })

    const unsubscribeCleared = window.syrusDesktop.onCredentialsCleared(() => {
      credentialsChanged = true
      queryClient.clear()
      setToken("")
      setError("")
      setAuthState("setup")
    })
    const unsubscribeSaved = isPreferencesView
      ? () => {}
      : window.syrusDesktop.onCredentialsSaved((credentials) => {
          credentialsChanged = true
          queryClient.clear()
          setUrl(credentials.url)
          setToken(credentials.token)
          setError("")
          setAuthState("authenticated")
        })

    return () => {
      isMounted = false
      unsubscribeCleared()
      unsubscribeSaved()
    }
  }, [isPreferencesView, queryClient])

  useEffect(() => {
    if (isRecordingHotkey) {
      hotkeyRecorderRef.current?.focus()
    }
  }, [isRecordingHotkey])

  const saveCredentials = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault()
    setError("")
    setIsSaving(true)

    try {
      const credentials = await window.syrusDesktop.saveCredentials({ url, token })
      setUrl(credentials.url)
      setToken(credentials.token)
      setAuthState(isPreferencesView ? "setup" : "authenticated")
    } catch (saveError) {
      setError(saveError instanceof Error ? saveError.message : t("renderer.credentials_save_failed"))
    } finally {
      setIsSaving(false)
    }
  }

  const chooseLocalProjectsRoot = async () => {
    const selectedPath = await window.syrusDesktop.chooseLocalProjectsRoot()
    if (selectedPath) {
      setLocalProjectsRoot(selectedPath)
      setSettingsSaved(false)
    }
  }

  const addRepoPathDraft = () => {
    setRepoPathDrafts((drafts) => [...drafts, { id: crypto.randomUUID(), repoSlug: "", localPath: "" }])
    setSettingsSaved(false)
  }

  const updateRepoPathDraft = (id: string, field: "repoSlug" | "localPath", value: string) => {
    setRepoPathDrafts((drafts) => drafts.map((draft) => (draft.id === id ? { ...draft, [field]: value } : draft)))
    setSettingsSaved(false)
  }

  const removeRepoPathDraft = (id: string) => {
    setRepoPathDrafts((drafts) => drafts.filter((draft) => draft.id !== id))
    setSettingsSaved(false)
  }

  const saveDesktopSettings = async () => {
    setSettingsError("")
    setSettingsSaved(false)
    setIsSavingSettings(true)

    try {
      const settings = await window.syrusDesktop.saveDesktopSettings({
        localProjectsRoot,
        localRepoPaths: Object.fromEntries(
          repoPathDrafts
            .map((draft) => [draft.repoSlug.trim(), draft.localPath.trim()] as const)
            .filter(([repoSlug, localPath]) => repoSlug !== "" && localPath !== "")
        )
      })
      setLocalProjectsRoot(settings.localProjectsRoot)
      setRepoPathDrafts(
        Object.entries(settings.localRepoPaths).map(([repoSlug, localPath]) => ({
          id: `${repoSlug}-${localPath}`,
          repoSlug,
          localPath
        }))
      )
      setSettingsSaved(true)
    } catch (settingsSaveError) {
      setSettingsError(settingsSaveError instanceof Error ? settingsSaveError.message : t("renderer.local_settings_save_failed"))
    } finally {
      setIsSavingSettings(false)
    }
  }

  const beginHotkeyRecording = () => {
    setHotkeyDraft(globalHotkey)
    setHotkeyStatus("")
    setHotkeyError("")
    setIsRecordingHotkey(true)
  }

  const recordHotkey = (event: ReactKeyboardEvent<HTMLDivElement>) => {
    event.preventDefault()
    event.stopPropagation()

    const accelerator = acceleratorFromEvent(event)
    if (accelerator) {
      setHotkeyDraft(accelerator)
    }
  }

  const cancelHotkeyRecording = () => {
    setHotkeyDraft(globalHotkey)
    setHotkeyError("")
    setIsRecordingHotkey(false)
  }

  const saveHotkey = async (nextHotkey = hotkeyDraft) => {
    setHotkeyError("")
    setHotkeyStatus("")
    setIsSavingHotkey(true)

    try {
      const result = await window.syrusDesktop.saveGlobalHotkey(nextHotkey)
      setGlobalHotkey(result.globalHotkey)
      setHotkeyDraft(result.globalHotkey)
      setIsRecordingHotkey(false)
      setHotkeyStatus(t(result.globalHotkey === "" ? "renderer.shortcut_cleared" : "renderer.shortcut_saved"))
    } catch (saveError) {
      setHotkeyError(saveError instanceof Error ? saveError.message : t("renderer.shortcut_save_failed"))
    } finally {
      setIsSavingHotkey(false)
    }
  }

  if (authState === "loading") {
    return (
      <main className="shell">
        <section className="panel panel--status" aria-label={t("renderer.loading_desktop")}>
          <p className="eyebrow">Syrus</p>
          <h1>{t("renderer.loading")}</h1>
        </section>
      </main>
    )
  }

  if (authState === "setup") {
    const tabClass = (tab: PreferencesTab) => ["preferences-tab", preferencesTab === tab ? "preferences-tab--active" : ""].join(" ")

    return (
      <main className="shell">
        <section className="panel" aria-label={t("renderer.settings")}>
          <div>
            <p className="eyebrow">Syrus</p>
            <h1>{t("renderer.connect_syrus")}</h1>
          </div>

          <div className="preferences-tabs" role="tablist" aria-label={t("renderer.preference_sections")}>
            <button
              type="button"
              className={tabClass("account")}
              role="tab"
              aria-selected={preferencesTab === "account"}
              aria-controls="preferences-account-panel"
              id="preferences-account-tab"
              onClick={() => setPreferencesTab("account")}
            >
              {t("renderer.account")}
            </button>
            <button
              type="button"
              className={tabClass("projects")}
              role="tab"
              aria-selected={preferencesTab === "projects"}
              aria-controls="preferences-projects-panel"
              id="preferences-projects-tab"
              onClick={() => setPreferencesTab("projects")}
            >
              {t("renderer.projects")}
            </button>
          </div>

          {preferencesTab === "account" ? (
            <form className="settings-form" id="preferences-account-panel" role="tabpanel" aria-labelledby="preferences-account-tab" onSubmit={saveCredentials}>
              {/* Most users never touch this: signing in inside the Syrus
                  window mints the token automatically. This manual form is
                  the fallback for non-admin accounts on shared instances
                  and scripted setups. */}
              <p className="status-line" style={{ margin: 0 }}>
                {t("renderer.signin_hint", { surface: t(window.syrusDesktop?.platform === "win32" ? "renderer.tray" : "renderer.menu_bar") })}
              </p>

              <label>
                <span>{t("renderer.instance_url")}</span>
                <input
                  autoFocus
                  required
                  type="url"
                  value={url}
                  placeholder="https://syrus.your-company.com"
                  onChange={(event) => setUrl(event.target.value)}
                />
              </label>

              <label>
                <span>{t("renderer.api_token")}</span>
                <div className="relative">
                  <input
                    required
                    className="w-full pr-9"
                    type={tokenVisible ? "text" : "password"}
                    value={token}
                    autoComplete="off"
                    onChange={(event) => setToken(event.target.value)}
                  />
                  <button
                    type="button"
                    className="absolute inset-y-0 right-2 flex items-center text-slate-400 hover:text-slate-600 dark:text-slate-500 dark:hover:text-slate-300"
                    aria-label={t(tokenVisible ? "renderer.hide_token" : "renderer.show_token")}
                    aria-pressed={tokenVisible}
                    onClick={() => setTokenVisible((visible) => !visible)}
                  >
                    <EyeIcon crossed={tokenVisible} />
                  </button>
                </div>
              </label>

              {error ? <p className="form-error">{error}</p> : null}

              <div className="form-actions">
                {/* Opens the instance's own account-settings page (generate/rotate/revoke) in the app window. */}
                <button type="button" className="link-button" onClick={() => window.syrusDesktop.openTokenDocs()}>
                  {t("renderer.get_token")}
                </button>
                <button type="submit" className="primary-button" disabled={isSaving}>
                  {isSaving ? t("common.save") : t("common.save")}
                </button>
              </div>

              <section className="settings-section" aria-label={t("renderer.shortcut_settings")}>
                <div>
                  <h2>{t("renderer.keyboard_shortcut")}</h2>
                </div>

                <div className="shortcut-row">
                  <div className="shortcut-details">
                    <span className={globalHotkey ? "shortcut-pill" : "shortcut-pill shortcut-pill--empty"}>{displayHotkey(globalHotkey)}</span>
                    {isRecordingHotkey ? (
                      <div
                        ref={hotkeyRecorderRef}
                        className="shortcut-recorder"
                        aria-label={t("renderer.shortcut_recorder")}
                        tabIndex={0}
                        onKeyDown={recordHotkey}
                      >
                        <span>{t("renderer.press_shortcut")}</span>
                        <strong>{hotkeyDraft ? displayHotkey(hotkeyDraft) : t("renderer.waiting_keys")}</strong>
                      </div>
                    ) : null}
                  </div>

                  {isRecordingHotkey ? (
                    <div className="shortcut-actions">
                      <button type="button" className="primary-button" disabled={isSavingHotkey || hotkeyDraft.trim() === ""} onClick={() => saveHotkey()}>
                        {isSavingHotkey ? t("common.save") : t("common.save")}
                      </button>
                      <button type="button" className="secondary-button" disabled={isSavingHotkey} onClick={cancelHotkeyRecording}>
                        {t("common.cancel")}
                      </button>
                    </div>
                  ) : (
                    <div className="shortcut-actions">
                      <button type="button" className="secondary-button" onClick={beginHotkeyRecording}>
                        {t("renderer.edit")}
                      </button>
                      <button type="button" className="secondary-button" disabled={isSavingHotkey || globalHotkey === ""} onClick={() => saveHotkey("")}>
                        {t("renderer.clear")}
                      </button>
                    </div>
                  )}
                </div>

                {hotkeyError ? <p className="form-error">{hotkeyError}</p> : null}
                {hotkeyStatus ? <p className="form-success">{hotkeyStatus}</p> : null}
              </section>
            </form>
          ) : (
            <div className="settings-form">
              <section
                className="settings-section settings-section--flush"
                id="preferences-projects-panel"
                role="tabpanel"
                aria-labelledby="preferences-projects-tab"
                aria-label={t("renderer.local_checkout_settings")}
              >
                <div>
                  <h2>{t("renderer.local_checkout")}</h2>
                </div>

                <CliInstallSection />

                <label>
                  <span>{t("renderer.local_projects_root")}</span>
                  <div className="input-with-button">
                    <input
                      type="text"
                      value={localProjectsRoot}
                      placeholder={window.syrusDesktop?.platform === "win32" ? "C:\\Users\\you\\src" : "/Users/you/src"}
                      onChange={(event) => {
                        setLocalProjectsRoot(event.target.value)
                        setSettingsSaved(false)
                      }}
                    />
                    <button type="button" className="secondary-button" onClick={chooseLocalProjectsRoot}>
                      {t("renderer.choose")}
                    </button>
                  </div>
                </label>

                <div className="repo-paths-header">
                  <span>{t("renderer.repo_overrides")}</span>
                  <button type="button" className="secondary-button" onClick={addRepoPathDraft}>
                    {t("renderer.add_row")}
                  </button>
                </div>

                {repoPathDrafts.length > 0 ? (
                  <div className="repo-paths-table">
                    {repoPathDrafts.map((draft) => (
                      <div className="repo-path-row" key={draft.id}>
                        <input
                          type="text"
                          value={draft.repoSlug}
                          placeholder="owner/repo"
                          aria-label={t("renderer.repository_slug")}
                          onChange={(event) => updateRepoPathDraft(draft.id, "repoSlug", event.target.value)}
                        />
                        <input
                          type="text"
                          value={draft.localPath}
                          placeholder={window.syrusDesktop?.platform === "win32" ? "C:\\absolute\\path\\to\\repo" : "/absolute/path/to/repo"}
                          aria-label={t("renderer.repository_path")}
                          onChange={(event) => updateRepoPathDraft(draft.id, "localPath", event.target.value)}
                        />
                        <button
                          type="button"
                          className="remove-row-button"
                          aria-label={t("renderer.remove_override", { repository: draft.repoSlug || t("renderer.repository_override") })}
                          onClick={() => removeRepoPathDraft(draft.id)}
                        >
                          {t("renderer.remove")}
                        </button>
                      </div>
                    ))}
                  </div>
                ) : null}

                {settingsError ? <p className="form-error">{settingsError}</p> : null}
                {settingsSaved ? <p className="form-success">{t("renderer.local_settings_saved")}</p> : null}

                <div className="form-actions form-actions--end">
                  <button type="button" className="primary-button" disabled={isSavingSettings} onClick={saveDesktopSettings}>
                    {t(isSavingSettings ? "renderer.saving" : "renderer.save_local_settings")}
                  </button>
                </div>
              </section>
            </div>
          )}
        </section>

        {appVersion ? <p className="pb-4 text-center text-xs text-slate-400 dark:text-slate-500">Syrus v{appVersion}</p> : null}
      </main>
    )
  }

  return isComposeView ? <ComposeView instanceUrl={url} /> : <InboxView instanceUrl={url} />
}
