import type { ReactNode } from "react"
import type { Rank } from "./ranking"
import type { VisitObserver } from "./visits"
import type { Target, Tab } from "./types"

export type RowTool = {
  id: string
  label: string
  icon: ReactNode
  // Pressed state, for toggles such as a favorite star.
  pressed?: boolean
  onSelect: (target: Target) => void
}

export type ResultState = { active: boolean; query: string }

// Everything a feature may contribute to the dialog without the dialog knowing
// about it. All members are optional; the dialog is complete without them.
export type GoToHooks = {
  /** Replaces the default ordering of the Results group. */
  rank?: Rank
  /** Extra buttons on a row, reachable by pointer and through the F6 focus path. */
  rowTools?: (target: Target) => RowTool[]
  /** Return true when the activation was handled; otherwise the route is opened. */
  onActivate?: (target: Target, info: { newTab: boolean }) => boolean | void
  /** Explicit (dialog) and foreground (route change) visits of known targets. */
  onVisit?: VisitObserver
  /** Plugin-neutral replacement for a row's text content. */
  renderResult?: (target: Target, state: ResultState) => ReactNode | undefined
  /** Slots shown above Navigation while the query is empty. */
  favorites?: readonly Target[]
  recents?: readonly Target[]
  /** Optional tabs in addition to the manifest's tabs. */
  tabs?: readonly Tab[]
}
