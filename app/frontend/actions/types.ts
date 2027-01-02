import type { ComponentType } from "react"

export type Target = Readonly<{ type: string; id: string; revision: string }>
export type Choice = Target & { readonly label: string }
export type Published = { current?: Target; focus?: Target; selection?: readonly Target[] }
export type Scope = { account: number; route: string; plugins: readonly string[]; accessVersion: string }
export type Context = Readonly<Scope & Published & { selection: readonly Target[] }>
export type Invocation = { id: string; context: Context; targets: readonly Target[]; signal: AbortSignal }
export type Result = { status: "completed" | "handoff" | "cancelled"; message?: string; invalidate?: readonly string[] }
export type Flow = "direct" | "picker" | "form" | "confirmation" | "form-confirmation" | "protected"
export type Presentation = {
  key: string
  inventory: readonly number[]
  group: string
  label: string
  description?: string
  consequence?: string
  fields?: readonly { key: string; label: string; type?: "text" | "number"; options?: readonly { value: string; label: string }[]; optional?: boolean }[]
  aliases: readonly string[]
  icon: ComponentType<{ className?: string }>
  target: "global" | "current" | "focus" | "selection" | "explicit"
  flow: Flow
  eligible(context: Context): boolean | string
}

export type Prepare = (invocation: Invocation, input: unknown) => () => Promise<Result>
export type Command = Presentation &
  (
    | { flow: Exclude<Flow, "protected">; prepare: Prepare }
    | { flow: "protected"; handoff(request: Invocation): Promise<Result & { status: "handoff" | "cancelled" }> }
  )

export function prepareWorkflow(command: Command, invocation: Invocation, input: unknown) {
  if (command.flow === "protected") return () => command.handoff(invocation)
  return command.prepare(invocation, structuredClone(input))
}

// Parse at the owner boundary. Capture the validated values before review.
export function adapter<T>(parse: (input: unknown) => T, run: (request: Invocation, input: T) => Promise<Result>): Prepare {
  return (request, input) => {
    const value = parse(input)
    return () => run(request, value)
  }
}

export type Provider = {
  source: "browser" | "server"
  commands(context: Context): readonly Command[]
  lookup?(key: string, query: string, context: Context, signal: AbortSignal): Promise<Choice[]>
}
export type ActionModule = { default: Provider }
export type Row = Omit<Presentation, "eligible"> & { id: string; disabled?: string }
