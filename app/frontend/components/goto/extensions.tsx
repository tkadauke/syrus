import { createContext, useContext, type ReactNode } from "react"
import type { PersonalScore, Rank } from "../../navigation/ranking"
import type { Target } from "../../navigation/types"
import type { VisitObserver } from "../../navigation/visits"

export type GoToRowTool = {
  id: string
  label: string
  icon: ReactNode
  pressed?: boolean
  onSelect: (target: Target) => void
}

export type GoToActivation = "same_tab" | "new_tab"

/**
 * Plugin-neutral extension points for the quick-navigation dialog. The dialog owns no
 * catalog data: favorites, recents, ranking, row tools, custom result
 * rendering, activation and foreground-visit observation are all supplied
 * from outside, and every slot is optional.
 */
export type GoToExtensions = {
  favorites?: readonly Target[]
  recents?: readonly Target[]
  rank?: Rank
  /** Per-user scoring (0..100) for the default ranking; only orders rows that match equally well. */
  personalScore?: PersonalScore
  rowTools?: (target: Target) => readonly GoToRowTool[]
  /** Replace the title/meta area of a row. Return null/undefined for the default rendering. */
  renderResult?: (target: Target, state: { active: boolean; query: string }) => ReactNode
  /** Return false to claim the activation (the dialog still closes, nothing navigates). */
  onActivate?: (target: Target, mode: GoToActivation) => boolean | void
  /** Called only for same-tab (foreground) visits. */
  onVisit?: VisitObserver
}

const GoToExtensionsContext = createContext<GoToExtensions>({})

export function GoToExtensionsProvider({ value, children }: { value: GoToExtensions; children: ReactNode }) {
  return <GoToExtensionsContext.Provider value={value}>{children}</GoToExtensionsContext.Provider>
}

export function useGoToExtensions() {
  return useContext(GoToExtensionsContext)
}
