import type { Target } from "../../navigation/types"

const PATHS = {
  actions: "M5 5l7 7-7 7M13 19h7",
  next: "M9 5l7 7-7 7",
  enter: "M20 5v10H4m5-5-5 5 5 5",
  navigate: "M21 3 3 11l8 2 2 8z",
  search: "M20 20l-5-5 M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0",
  queue: "M4 4h16v4H4z M4 12h10M4 17h7M16 14l5 4-5 4z",
  review: "M5 3h10l4 4v13H5z M14 3v5h5M8 14l2 2 5-5",
  key: "M14 13a5.5 5.5 0 1 0-3-3L3 18v3h4v-3h3v-3zM17 7h.1",
  folder: "M3 19V5h7l2 2h9v12zM3 10h18",
  chat: "M20 11a8 8 0 0 1-8 8H9l-6 2 2-5a8.5 8.5 0 1 1 15-5z",
  epic: "M12 2 2 7l10 5 10-5zM2 12l10 5 10-5M2 17l10 5 10-5",
  job: "M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M8 12l3 3 5-6",
  doc: "M5 3h10l4 4v14H5zM14 3v5h5M8 12h8M8 16h6",
  grid: "M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z",
  star: "M12 2l3 6.3 7 1-5 4.9 1.2 7-6.2-3.3-6.2 3.3 1.2-7-5-4.9 7-1z",
  pulse: "M2 12h5l3-8 4 16 3-8h5",
  clock: "M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M12 7v5l4 2"
} as const

export type GoToIconName = keyof typeof PATHS

export function GoToIcon({ name, className }: { name: GoToIconName; className?: string }) {
  return (
    <svg
      aria-hidden="true"
      className={className ?? "h-[18px] w-[18px] shrink-0"}
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="1.7"
      viewBox="0 0 24 24"
    >
      <path d={PATHS[name]} />
    </svg>
  )
}

// Sidebar/plugin icon references -> the dialog's small glyph set.
const REFERENCE_ICONS: Record<string, GoToIconName> = {
  activity: "pulse",
  admin: "key",
  dashboard: "grid",
  database: "queue",
  document: "doc",
  lock: "key",
  mockup: "doc",
  repository: "folder",
  schedule: "clock",
  server: "queue",
  spending: "pulse",
  terminal: "queue",
  team: "grid",
  timeline: "clock"
}

export type GoToTone = "neutral" | "job" | "chat" | "epic" | "doc"

export function targetIcon(target: Target): { name: GoToIconName; tone: GoToTone } {
  const slugPrefix = target.slug?.split("-")[0]?.toUpperCase()
  if (target.category === "jobs" || slugPrefix === "JOB" || slugPrefix === "RUN" || slugPrefix === "WF") return { name: "job", tone: "job" }
  if (target.category === "chats" || slugPrefix === "CHAT") return { name: "chat", tone: "chat" }
  if (target.category === "epics" || slugPrefix === "EPIC") return { name: "epic", tone: "epic" }
  if (slugPrefix === "DOC") return { name: "doc", tone: "doc" }
  return { name: (target.icon && REFERENCE_ICONS[target.icon]) || "grid", tone: "neutral" }
}

// Semantic tints for the 32px icon tile; the active row overrides to the brand tint.
export const TONE_CLASSES: Record<GoToTone, string> = {
  neutral: "bg-neutral-surface text-neutral-text",
  job: "bg-info-surface text-info-text",
  chat: "bg-success-surface text-success-text",
  epic: "bg-brand/10 text-brand",
  doc: "bg-warning-surface text-warning-text"
}
