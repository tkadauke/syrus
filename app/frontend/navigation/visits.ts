import type { Target } from "./types"

export type VisitObserver = (destination: Pick<Target, "id" | "owner" | "parentId">, explicit: boolean) => void
