import { useEffect, useLayoutEffect } from "react"
import { useQuery, useQueryClient, type QueryClient } from "@tanstack/react-query"
import { fetchBootstrap, type BootstrapPayload } from "../api/bootstrap"
import { patchJson } from "../api/client"
import { modalOpen, shortcutOwnedBy } from "../components/goto/shortcut"

export type Shortcut = NonNullable<NonNullable<BootstrapPayload["current_user"]>["action_shortcut"]>
export const defaultShortcut: Shortcut = { character: ">", enabled: true }

export function shortcutError(character: string, reserved: readonly string[] = []) {
  if (!/^[\p{L}\p{N}\p{P}\p{S}]$/u.test(character)) return "invalid"
  if (["g", "?", "/", "n", "p", ...reserved].includes(character.toLowerCase())) return "conflict"
}

export function parseShortcut(input: unknown, current: Shortcut, reserved: readonly string[]): Shortcut {
  if (
    !input ||
    typeof input !== "object" ||
    !("character" in input) ||
    !("enabled" in input) ||
    typeof input.character !== "string" ||
    shortcutError(input.character, input.enabled === false && current.character === input.character ? [] : reserved) ||
    typeof input.enabled !== "boolean"
  )
    throw new TypeError()
  return { character: input.character, enabled: input.enabled }
}

// Lazy providers run outside React. Only expose the mounted shell's active account.
let owner: QueryClient | undefined
export function useActionPreferencesOwner() {
  const client = useQueryClient()
  useLayoutEffect(() => {
    owner = client
    return () => {
      if (owner === client) owner = undefined
    }
  }, [client])
}

export function currentPreferences(account: number) {
  const user = owner?.getQueryData<BootstrapPayload>(["bootstrap"])?.current_user
  return user?.id === account ? user : undefined
}

export function currentShortcut(account: number) {
  return currentPreferences(account)?.action_shortcut
}

export async function saveShortcut(account: number, expected: Shortcut, shortcut: Shortcut) {
  const client = owner
  if (!client || currentShortcut(account) !== expected) throw new Error("Stale account or shortcut")
  try {
    const result = await patchJson<{ shortcut: Shortcut }>("/api/v1/app/actions/shortcut", {
      account,
      expected,
      shortcut: parseShortcut(shortcut, expected, currentPreferences(account)?.action_reserved_keys ?? [])
    })
    client.setQueryData<BootstrapPayload>(["bootstrap"], (data) =>
      data?.current_user?.id === account ? { ...data, current_user: { ...data.current_user, action_shortcut: result.shortcut } } : data
    )
  } catch (error) {
    if (currentShortcut(account)) void client.invalidateQueries({ queryKey: ["me"] })
    throw error
  }
}

export function useActionPreferences() {
  const { data } = useQuery<BootstrapPayload>({ queryKey: ["bootstrap"], queryFn: fetchBootstrap, enabled: false })
  return { account: data?.current_user?.id ?? 0, shortcut: data?.current_user?.action_shortcut, reserved: data?.current_user?.action_reserved_keys ?? [] }
}

// Match the produced character, including Shift on layouts that need it.
export function useActionShortcut(open: () => void) {
  const { account, shortcut } = useActionPreferences()
  useEffect(() => {
    if (!shortcut?.enabled || shortcutError(shortcut.character)) return
    function handle(event: KeyboardEvent) {
      if (event.key !== shortcut?.character || event.defaultPrevented || event.repeat || event.isComposing || event.keyCode === 229) return
      if (event.metaKey || event.ctrlKey || event.altKey || event.getModifierState("AltGraph")) return
      if (modalOpen() || shortcutOwnedBy(document.activeElement) || event.composedPath().some(shortcutOwnedBy)) return
      if (currentShortcut(account) !== shortcut) return
      event.preventDefault()
      open()
    }
    window.addEventListener("keydown", handle)
    return () => window.removeEventListener("keydown", handle)
  }, [account, shortcut, open])
}
