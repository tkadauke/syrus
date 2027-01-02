import type { ComponentType, RefObject } from "react"
import type { Context, Presentation, Target } from "../actions/types"

export const scopeOrder = ["global", "route", "panel", "collection", "widget", "dialog"] as const
export type ShortcutScope = (typeof scopeOrder)[number]
export type ShortcutRoot = RefObject<HTMLElement | null>

// All strings shown to the user are already translated by the surface.
export interface ShortcutDefinition extends Pick<Presentation, "icon" | "label" | "aliases" | "group"> {
  id: string
  surface: string
  scope: ShortcutScope
  defaultCombo: string
  groupOrder?: number
  order?: number
  hint?: string
  contextual?: boolean
  plugin?: string
}

export interface ShortcutBinding extends ShortcutDefinition {
  root?: ShortcutRoot
  available?: boolean
  eligible?: Presentation["eligible"]
  target?: Target
  movement?: boolean
  allowWhileTyping?: boolean
  run(event: KeyboardEvent, context: Context): void
}

export type ShortcutCatalog = (context: Context) => readonly ShortcutDefinition[]
export type ShortcutModule = { default: ShortcutCatalog }
export interface ShortcutPreferences {
  singleCharacter: boolean
  hints: boolean
  disabledIds: readonly string[]
}
export const defaultShortcutPreferences: ShortcutPreferences = { singleCharacter: true, hints: true, disabledIds: [] }
