// Class strings for the quick-navigation dialog, kept out of JSX so each layout decision is named.
// Values follow the approved mockup: 680px panel, 49px rows, 32px icon tiles, 620px mobile breakpoint.
export const styles = {
  panel:
    "flex w-[min(680px,100%)] flex-col overflow-hidden rounded-[13px] bg-surface text-text shadow-[0_24px_90px_#110d1040,0_3px_12px_#18151a30] min-[621px]:rounded-[17px]",
  bar: "flex shrink-0 items-center gap-3 px-[22px] pb-[13px] pt-[19px] max-[620px]:gap-2 max-[620px]:px-3.5 max-[620px]:pb-2.5 max-[620px]:pt-[15px]",
  input: "min-w-0 flex-1 border-0 bg-transparent p-0 py-0.5 text-[19px] text-text caret-brand outline-none placeholder:text-text-muted max-[620px]:text-[17px]",
  closeButton:
    "inline-flex shrink-0 items-center justify-center rounded-md p-0 text-sm text-text-muted hover:bg-surface-raised focus-visible:outline focus-visible:outline-2 focus-visible:outline-brand max-[620px]:min-h-[44px] max-[620px]:px-2",
  escKey:
    "inline-flex h-[21px] min-w-[21px] items-center justify-center rounded-[5px] border border-border bg-surface px-[5px] text-xs text-text-muted shadow-[0_1px_var(--color-border)] max-[620px]:hidden",
  tabs: "flex shrink-0 items-center gap-[23px] overflow-x-auto border-b border-border px-[22px] max-[620px]:justify-between max-[620px]:gap-0 max-[620px]:px-3.5",
  list: "min-h-[235px] flex-1 overflow-auto overscroll-contain px-2.5 pb-2.5 max-[620px]:min-h-[200px] max-[620px]:px-1.5 max-[620px]:pb-2",
  edit: "rounded py-0.5 text-xs font-medium normal-case tracking-normal text-brand hover:bg-surface-raised focus-visible:outline-2 max-[620px]:p-2",
  heading:
    "mx-3 mb-1.5 mt-3.5 flex min-h-5 items-center justify-between text-[11px] font-semibold uppercase tracking-[1.1px] text-text-muted max-[620px]:mx-[9px]",
  status: "mx-3 mt-2 flex items-center gap-2 text-xs text-text-muted",
  tool: "rounded-md p-[5px] text-text-muted hover:bg-black/10 focus-visible:outline focus-visible:outline-2 focus-visible:outline-brand max-[620px]:p-2",
  footer:
    "flex shrink-0 items-center gap-[18px] border-t border-border bg-surface-raised px-[21px] py-[13px] text-xs text-text-muted max-[620px]:px-3.5 max-[620px]:py-2",
  optOut:
    "ml-auto rounded px-1 text-xs text-text-muted underline-offset-2 hover:underline focus-visible:outline focus-visible:outline-2 focus-visible:outline-brand",
  footerKey:
    "inline-flex h-[21px] min-w-[21px] items-center justify-center rounded-[5px] border border-border bg-surface px-[5px] text-xs text-text-muted shadow-[0_1px_var(--color-border)]",
  backdrop: [
    "fixed inset-0 z-50 flex items-start justify-center bg-[#201e2291] backdrop-blur-[3px] px-3 pb-3.5",
    "pt-[max(12px,env(safe-area-inset-top))] sm:pt-[clamp(12px,9vh,108px)]",
    "max-[620px]:px-[max(7px,env(safe-area-inset-left))] max-[620px]:pt-[max(12px,env(safe-area-inset-top))]"
  ].join(" "),
  mark: "rounded-sm bg-warning-surface text-inherit",
  tabBase:
    "whitespace-nowrap border-0 border-b-2 px-0.5 pb-3 pt-[11px] text-[13px] font-medium max-[620px]:min-h-[44px] " +
    "focus-visible:outline focus-visible:outline-2 focus-visible:outline-brand",
  tabOn: "border-brand text-brand",
  tabOff: "border-transparent text-text-muted hover:bg-surface-raised",
  rowBase:
    "flex min-h-[49px] cursor-pointer items-center gap-[11px] rounded-[9px] py-[7px] pl-3 pr-[11px] max-[620px]:min-h-[57px] max-[620px]:gap-2 max-[620px]:p-2",
  rowActive: "bg-brand/10 text-brand-emphasis",
  rowIdle: "hover:bg-surface-raised",
  iconTile: "grid h-8 w-8 shrink-0 place-items-center rounded-lg",
  iconTileActive: "bg-brand/20 text-brand",
  detail: "mt-[3px] block truncate text-xs text-text-muted",
  slug: "whitespace-nowrap font-mono text-[11.5px] text-text-muted max-[620px]:text-[10px]",
  crumb: "block max-w-[36%] truncate text-xs text-text-muted max-[620px]:hidden",
  triggerTouch:
    "inline-flex h-11 w-11 items-center justify-center rounded text-text-secondary hover:bg-surface-raised hover:text-brand " +
    "focus-visible:outline focus-visible:outline-2 focus-visible:outline-brand",
  trigger:
    "inline-flex h-9 items-center gap-2 rounded-[var(--radius-control)] border border-border bg-surface px-3 text-sm text-text shadow-sm " +
    "hover:bg-surface-raised focus-visible:outline focus-visible:outline-2 focus-visible:outline-brand",
  triggerKey: "inline-flex h-[21px] min-w-[21px] items-center justify-center rounded-[5px] border border-border bg-surface px-[5px] text-xs text-text-muted"
} as const
