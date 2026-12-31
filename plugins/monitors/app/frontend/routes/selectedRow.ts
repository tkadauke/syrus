// A stable ref focuses the bookmark once the asynchronous list mounts.
// Background refreshes must leave focus on the user's current control.
function focusRow(row: HTMLLIElement | null) {
  row?.focus()
}

export function selectedRow(id: number, selectedId?: string) {
  return selectedId === String(id) ? { "aria-current": "location" as const, tabIndex: -1, ref: focusRow } : {}
}
