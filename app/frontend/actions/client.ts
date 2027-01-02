import { postJson } from "../api/client"
import { reportHandledError } from "../lib/handledErrorReporting"
import { subscribeToPluginContributions } from "../pluginContributionRegistry"
import type { ActionContext } from "./context"
import { providers } from "./providers"
import { prepareWorkflow } from "./types"
import type { Choice, Command, Context, Provider, Result, Row, Target } from "./types"

type Hooks = {
  // A dedicated menu waits for one provider and can surface its read failures.
  local?: { owner: string; failed(operation: "discover" | "lookup"): void }
  result?(result: Result): void
  invalidate?(keys: readonly string[]): void
  stale?(): void
}
type Visibility = { key: string; disabled: string | null }
type Entry = { row: Row; command: Command; provider: Provider; owner: string }
const limit = 40
const localReadMs = 30000

function targetsFor(command: Command, context: Context, choice?: Choice): readonly Target[] {
  const single = (target?: Target) => (target ? [target] : [])
  return {
    current: single(context.current),
    focus: single(context.focus),
    explicit: single(choice),
    global: [],
    selection: context.selection
  }[command.target]
}

function valid(targets: readonly Target[]) {
  return (
    targets.length <= limit &&
    targets.every((t) => [t.type, t.id, t.revision].every((s) => typeof s === "string" && s.trim())) &&
    new Set(targets.map((t) => JSON.stringify([t.type, t.id]))).size === targets.length
  )
}

async function read<T>(path: "discover" | "lookup", context: Context, provider: string, signal: AbortSignal, extra = {}) {
  const { account, current, focus, route, selection } = context
  const response = await postJson<{ rows: T[]; failed: boolean }>(
    "/api/v1/app/actions/" + path,
    { account, current, focus, route, selection, provider, ...extra },
    signal
  )
  if (response.failed) throw new Error("Action provider unavailable")
  return response.rows.slice(0, limit)
}

// Also bound loaders and browser callbacks that ignore AbortSignal.
async function bounded<T>(parent: AbortSignal, work: (signal: AbortSignal) => Promise<T>, timeout = 1500) {
  const signal = AbortSignal.any([parent, AbortSignal.timeout(timeout)])
  signal.throwIfAborted()
  let abort: () => void
  const stopped = new Promise<never>((_, reject) => {
    abort = () => reject(signal.reason)
    signal.addEventListener("abort", abort, { once: true })
  })
  try {
    return await Promise.race([stopped, work(signal)])
  } finally {
    signal.removeEventListener("abort", abort!)
  }
}

async function discover(owner: string, provider: Provider, context: Context, signal: AbortSignal): Promise<Entry[]> {
  if (provider.source !== "browser" && provider.source !== "server") return []
  const visible = provider.source === "server" ? await read<Visibility>("discover", context, owner, signal) : undefined
  const commands = provider.commands(context)
  return commands.slice(0, limit).flatMap((command) => {
    const { key, inventory, group, label, aliases, icon, target, flow } = command
    if (!/^[a-zA-Z][a-zA-Z0-9_-]{0,79}$/.test(key) || commands.filter((item) => item.key === key).length !== 1) return []
    if (!inventory.every((id) => Number.isSafeInteger(id) && id > 0)) return []
    const status = visible?.find((item) => item.key === key)
    if (visible && !status) return []
    const targets = targetsFor(command, context)
    if (!valid(targets) || (!targets.length && target !== "global" && target !== "explicit")) return []
    const eligibility = command.eligible(context)
    if (!eligibility) return []
    const disabled = status?.disabled ?? (eligibility === true ? undefined : eligibility)
    const row = Object.freeze({ id: owner + "." + key, key, inventory, group, label, aliases, icon, target, flow, disabled })
    return [{ row, command, provider, owner }]
  })
}

export class ActionClient {
  private epoch = new AbortController()
  private picker = new AbortController()
  private entries = new Map<Row, Entry>()
  private choices = new Map<Choice, Row>()
  private readonly unsubscribe: (() => void)[]
  private closed = false
  private busy = false

  constructor(
    private context: ActionContext,
    private hooks: Hooks = {}
  ) {
    this.unsubscribe = [
      context.subscribe(() => this.invalidate()),
      subscribeToPluginContributions(({ kind }) => {
        if (kind === "action_provider") this.invalidate()
      })
    ]
  }

  dispose() {
    this.closed = true
    this.unsubscribe.forEach((remove) => remove())
    this.invalidate()
  }

  invalidate() {
    this.clear()
    if (!this.closed) this.hooks.stale?.()
  }

  private clear() {
    this.epoch.abort()
    this.epoch = new AbortController()
    this.picker.abort()
    this.entries.clear()
    this.choices.clear()
  }

  async search(query: string, cancel: AbortSignal, options?: { include?: (provider: string) => boolean; onIncomplete?: () => void }) {
    this.clear()
    const context = this.context.snapshot()
    if (this.closed || !context.account || query.length > 256 || !valid(context.selection)) return []
    const signal = AbortSignal.any([cancel, this.epoch.signal])
    const terms = query.trim().toLocaleLowerCase().split(/\s+/)
    const local = this.hooks.local
    const sources = providers(context.plugins).filter(({ id }) => (!local || id === local.owner) && (options?.include?.(id) ?? true))
    const batches: Entry[][] = []
    const budget = local ? signal : AbortSignal.any([signal, AbortSignal.timeout(3000)])
    let next = 0
    // Limit concurrent reads and preserve provider order regardless of latency.
    const worker = async () => {
      while (!budget.aborted && next < sources.length) {
        const index = next++
        const { id, load } = sources[index]
        try {
          batches[index] = await bounded(
            budget,
            async (deadline) => {
              const module = await load()
              deadline.throwIfAborted()
              const entries = await discover(id, module.default, this.context.snapshot(id), deadline)
              return entries.filter(({ row }) => {
                const text = [row.group, row.label, ...row.aliases].join(" ").toLocaleLowerCase()
                return terms.every((term) => text.includes(term))
              })
            },
            local ? localReadMs : undefined
          )
        } catch (error) {
          if (!signal.aborted) local?.failed("discover")
          if (!signal.aborted) reportHandledError(error, { surface: "actions", operation: "discover", stage: "provider", recoverability: "retryable" })
        }
      }
    }
    await Promise.all(Array.from({ length: Math.min(4, sources.length) }, worker))
    if (signal.aborted) return []
    // A missing batch failed or ran out of time. An empty batch completed successfully.
    if (sources.some((_, index) => !batches[index])) options?.onIncomplete?.()
    for (const entry of batches.flat().slice(0, limit)) this.entries.set(entry.row, entry)
    return [...this.entries.keys()]
  }

  async lookup(row: Row, query: string, cancel: AbortSignal) {
    this.picker.abort()
    this.picker = new AbortController()
    this.choices.clear()
    const entry = this.entries.get(row)
    if (!entry || row.disabled || row.target !== "explicit" || query.length > 256) return []
    const { provider, owner } = entry
    const context = this.context.snapshot(owner)
    const signal = AbortSignal.any([cancel, this.picker.signal])
    try {
      const rows = await bounded(
        signal,
        (deadline) =>
          provider.source === "server"
            ? read<Choice>("lookup", context, owner, deadline, { command: row.key, query })
            : (provider.lookup?.(row.key, query, context, deadline) ?? Promise.resolve([])),
        this.hooks.local ? localReadMs : undefined
      )
      const choices = rows.slice(0, limit)
      if (signal.aborted || !valid(choices) || choices.some((choice) => !choice.label.trim())) return []
      for (const choice of choices) this.choices.set(Object.freeze({ ...choice }), row)
      return [...this.choices.keys()]
    } catch (error) {
      if (!signal.aborted) this.hooks.local?.failed("lookup")
      if (!signal.aborted) reportHandledError(error, { surface: "actions", operation: "lookup", stage: "provider", recoverability: "retryable" })
      return []
    }
  }

  prepare(row: Row, input?: unknown, choice?: Choice) {
    const entry = this.entries.get(row)
    if (!entry || row.disabled || (row.target === "explicit" ? !choice || this.choices.get(choice) !== row : !!choice)) return
    const context = this.context.snapshot(entry.owner)
    const targets = targetsFor(entry.command, context, choice)
    const signal = this.epoch.signal
    const run = prepareWorkflow(entry.command, { id: row.id, context, targets, signal }, input)
    const confirmation = row.flow === "confirmation" || row.flow === "form-confirmation"
    return {
      confirmation,
      targets: structuredClone(targets),
      execute: async (confirmed = false) => {
        if (this.busy || signal.aborted || (confirmation && !confirmed) || (choice && this.choices.get(choice) !== row)) return
        if (entry.command.eligible(this.context.snapshot(entry.owner)) !== true) return
        this.busy = true
        this.entries.delete(row)
        try {
          const result = await run()
          if (signal.aborted) return
          this.hooks.invalidate?.(result.invalidate ?? [])
          this.hooks.result?.(result)
          return result
        } finally {
          this.busy = false
          if (!signal.aborted) this.invalidate()
        }
      }
    }
  }
}
