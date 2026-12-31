// Class strings for the Go to… dialog, kept as named constants so each surface
// reads as one decision. Colors are semantic tokens only; the layout numbers
// (dimensions, density, 620px breakpoint) follow the interaction mockup.
const MOBILE = "max-[620px]"
const FOCUS = "focus-visible:outline-2 focus-visible:outline-brand"

export const plainButton = `rounded px-1 text-xs text-text-secondary underline-offset-2 hover:underline ${FOCUS}`

export const backdrop = [
  "fixed left-0 right-0 top-0 z-[60] flex items-start justify-center",
  "bg-text-primary/55 backdrop-blur-[3px]",
  "px-3 pb-3.5 pt-[max(env(safe-area-inset-top),clamp(12px,9vh,108px))]",
  `${MOBILE}:px-[max(7px,env(safe-area-inset-left))] ${MOBILE}:pb-[max(12px,env(safe-area-inset-bottom))]`,
  `${MOBILE}:pt-[max(env(safe-area-inset-top),12px)]`
].join(" ")

export const panel = [
  "flex w-[min(680px,100%)] flex-col overflow-hidden rounded-[17px] bg-surface text-text-primary",
  "shadow-[0_24px_90px_#110d1040,0_3px_12px_#18151a30]",
  "max-h-[min(calc(var(--go-to-viewport-height,100dvh)*0.82),690px)]",
  `${MOBILE}:max-h-[calc(var(--go-to-viewport-height,100dvh)-24px)] ${MOBILE}:rounded-[13px]`
].join(" ")

export const searchBar = `flex items-center gap-3 px-[22px] pb-[13px] pt-[19px] ${MOBILE}:gap-2 ${MOBILE}:px-3.5 ${MOBILE}:pb-2.5 ${MOBILE}:pt-[15px]`

export const searchInput = [
  "min-w-0 flex-1 bg-transparent py-0.5 text-[19px] text-text-primary caret-brand outline-none",
  `placeholder:text-text-muted ${MOBILE}:text-[17px]`
].join(" ")

export const closeButton = `inline-flex min-h-[28px] items-center justify-center rounded-md px-1 text-text-secondary hover:bg-surface-raised ${FOCUS}`

export const tabBar = `flex items-center gap-[23px] border-b border-border px-[22px] ${MOBILE}:justify-between ${MOBILE}:gap-0 ${MOBILE}:px-3.5`

const tabBase = `-mb-px rounded-none border-b-2 px-0.5 pb-3 pt-[11px] text-[13px] font-medium ${FOCUS}`
export const tab = (on: boolean) => `${tabBase} ${on ? "border-brand text-brand" : "border-transparent text-text-secondary hover:text-text-primary"}`

export const list = `min-h-[235px] flex-1 overflow-auto overscroll-contain px-2.5 pb-2.5 ${MOBILE}:px-1.5 ${MOBILE}:pb-2`

export const heading = [
  "mx-3 mb-1.5 mt-3.5 flex min-h-5 items-center text-[11px] font-semibold uppercase tracking-[1.1px] text-text-muted",
  `${MOBILE}:mx-[9px] ${MOBILE}:mb-1 ${MOBILE}:mt-[13px]`
].join(" ")

export const emptyState = "px-3 py-[65px] text-center text-text-muted"

export const footer = [
  "flex items-center gap-[18px] border-t border-border bg-surface-raised px-[21px] py-[13px] text-xs text-text-secondary",
  `${MOBILE}:hidden`
].join(" ")

export const kbd = [
  "inline-flex h-[21px] min-w-[21px] items-center justify-center rounded-[5px] border border-border bg-surface px-[5px]",
  "font-sans text-xs text-text-secondary shadow-[0_1px_var(--color-border)]"
].join(" ")

export const row = (active: boolean) =>
  [
    "group flex min-h-[49px] cursor-pointer items-center gap-[11px] rounded-[9px] py-[7px] pl-3 pr-[11px]",
    `${MOBILE}:min-h-[57px] ${MOBILE}:gap-2 ${MOBILE}:p-2`,
    active ? "bg-brand/10 text-brand-emphasis" : "text-text-primary hover:bg-surface-raised"
  ].join(" ")

export const rowSecondary = (active: boolean, always: boolean) =>
  `mt-[3px] block truncate text-xs ${active ? "text-brand-emphasis/80" : "text-text-muted"} ${always ? "" : `hidden ${MOBILE}:block`}`

export const rowCrumb = `block max-w-[36%] truncate text-xs text-text-muted ${MOBILE}:hidden`

export const rowSlug = `whitespace-nowrap font-mono text-[11.5px] text-text-muted ${MOBILE}:text-[10px]`

export const rowTool = (active: boolean) =>
  [
    "inline-flex items-center justify-center rounded-md p-[5px] text-text-muted hover:bg-text-primary/10 focus-visible:opacity-100",
    FOCUS,
    active ? "" : "opacity-0 group-hover:opacity-100 [@media(pointer:coarse)]:opacity-100",
    `${MOBILE}:p-2 ${MOBILE}:opacity-100`
  ].join(" ")

export const mark = "rounded-[2px] bg-warning-surface text-inherit"

export const trigger = [
  "inline-flex h-9 min-w-9 items-center justify-center gap-1 rounded px-1.5 text-text-secondary",
  "hover:bg-surface-raised hover:text-brand-emphasis max-lg:min-h-[44px] max-lg:min-w-[44px]",
  FOCUS
].join(" ")

export const triggerKey = [
  "inline-flex h-[18px] min-w-[18px] items-center justify-center rounded border border-border px-1",
  "font-sans text-[11px] text-text-secondary"
].join(" ")
