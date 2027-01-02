import { useSyncExternalStore } from "react"
import type { Row } from "./types"

const limit = 8
const changed = "syrus:recent-actions"
const storageKey = (account: number) => "syrus.actions.recent." + account
const commandId = /^[a-zA-Z][a-zA-Z0-9_-]{0,79}(?:\.[a-zA-Z][a-zA-Z0-9_-]{0,79}){2}$/

function read(account: number) {
  try {
    return account ? localStorage.getItem(storageKey(account)) : null
  } catch {
    // handled-error-expected: Browser privacy settings can disable local storage.
    return null
  }
}

function ids(raw: string | null): string[] {
  try {
    const list: unknown = JSON.parse(raw ?? "[]")
    if (Array.isArray(list)) return [...new Set(list.filter((id) => typeof id === "string" && commandId.test(id)))].slice(0, limit)
  } catch {
    // handled-error-expected: Corrupt browser data is equivalent to an empty history.
  }
  return []
}

// Called only by the client after a completed, still-current execution.
export function recordCompletedAction(account: number, row: Row) {
  if (!account || row.disabled || row.id === "core.preferences.clear" || !commandId.test(row.id)) return
  const next = [row.id, ...ids(read(account)).filter((id) => id !== row.id)].slice(0, limit)
  try {
    localStorage.setItem(storageKey(account), JSON.stringify(next))
  } catch {
    // handled-error-expected: A storage quota must never change the outcome of an operation.
    return
  }
  window.dispatchEvent(new Event(changed))
}

export function clearRecentActions(account: number) {
  localStorage.removeItem(storageKey(account))
  window.dispatchEvent(new Event(changed))
}

function subscribe(listener: () => void) {
  window.addEventListener(changed, listener)
  window.addEventListener("storage", listener)
  return () => {
    window.removeEventListener(changed, listener)
    window.removeEventListener("storage", listener)
  }
}

// Intersect with fresh discovery on every render. Never reconstruct a row from storage.
export function useRecentActions(account: number, available: readonly Row[]) {
  const raw = useSyncExternalStore(subscribe, () => read(account))
  const visible = new Map(available.filter((row) => !row.disabled).map((row) => [row.id, row]))
  return ids(raw).flatMap((id) => visible.get(id) ?? [])
}
