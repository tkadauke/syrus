import type { Context, Target } from "./types"

export type Rank = (targets: readonly Target[], query: string, context: Context) => Target[]
