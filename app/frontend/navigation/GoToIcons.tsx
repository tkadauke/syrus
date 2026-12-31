import type { ReactNode } from "react"

const PATHS: Record<string, string> = {
  search: "M20 20l-5-5 M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0",
  folder: "M3 19V5h7l2 2h9v12zM3 10h18",
  chat: "M20 11a8 8 0 0 1-8 8H9l-6 2 2-5a8.5 8.5 0 1 1 15-5z",
  epic: "M12 2 2 7l10 5 10-5zM2 12l10 5 10-5M2 17l10 5 10-5",
  job: "M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M8 12l3 3 5-6",
  doc: "M5 3h10l4 4v14H5zM14 3v5h5M8 12h8M8 16h6",
  grid: "M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z",
  star: "M12 2l3 6.3 7 1-5 4.9 1.2 7-6.2-3.3-6.2 3.3 1.2-7-5-4.9 7-1z",
  pulse: "M2 12h5l3-8 4 16 3-8h5",
  clock: "M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M12 7v5l4 2",
  queue: "M4 4h16v4H4z M4 12h10M4 17h7M16 14l5 4-5 4z"
}

const CATEGORY_ICON: Record<string, string> = { jobs: "job", epics: "epic", chats: "chat", navigation: "grid" }

export function goToIconKey(icon: string | undefined, category: string) {
  if (icon && PATHS[icon]) return icon
  return CATEGORY_ICON[category] ?? "folder"
}

export function GoToIcon({ name, className = "h-[18px] w-[18px]" }: { name: string; className?: string }) {
  return (
    <svg
      aria-hidden="true"
      className={`${className} shrink-0`}
      fill="none"
      stroke="currentColor"
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeWidth="1.7"
      viewBox="0 0 24 24"
    >
      <path d={PATHS[name] ?? PATHS.folder} />
    </svg>
  )
}

// Category tints for the 32px icon tile, light and dark.
export function tileTone(icon: string, active: boolean) {
  if (active) return "bg-brand/20 text-brand"
  switch (icon) {
    case "job":
      return "bg-info-surface text-info-text"
    case "chat":
      return "bg-success-surface text-success-text"
    case "epic":
      return "bg-neutral-surface text-neutral-text"
    case "doc":
      return "bg-warning-surface text-warning-text"
    default:
      return "bg-surface-inset text-text-secondary"
  }
}

export type IconNode = ReactNode
