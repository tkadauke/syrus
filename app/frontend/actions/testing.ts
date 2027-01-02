import { ActionClient } from "./client"
import { ActionContext } from "./context"
import { registerActions } from "./providers"
import { adapter, type Command, type Provider } from "./types"

export const book = { type: "book", id: "1", revision: "1" }
export const scope = { account: 1, route: "/books", plugins: ["action_library"], accessVersion: "reader" }

type StandardCommand = Exclude<Command, { flow: "protected" }>

export function fixtureCommand(overrides: Partial<StandardCommand> = {}): StandardCommand {
  return {
    key: "renew",
    inventory: [],
    group: "Library",
    label: "Renew loan",
    aliases: ["extend"],
    icon: () => null,
    target: "current",
    flow: "confirmation",
    eligible: () => true,
    prepare: adapter(
      () => null,
      async () => ({ status: "completed", invalidate: ["loans"] })
    ),
    ...overrides
  }
}

export function actionHarness(provider: Provider | `core.${string}`, hooks: ConstructorParameters<typeof ActionClient>[1] = {}) {
  const unregister = typeof provider === "string" ? undefined : registerActions("action_library", "loans", { default: provider })
  const context = new ActionContext(scope)
  context.publish({ current: book })
  const client = new ActionClient(context, hooks)
  const signal = new AbortController().signal
  return {
    context,
    client,
    signal,
    search: (query = "") => client.search(query, signal, { include: (id) => (typeof provider === "string" ? id === provider : !id.startsWith("core.")) }),
    dispose() {
      client.dispose()
      unregister?.()
    }
  }
}
