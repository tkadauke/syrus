import { actionAdapter, type ActionCommand, type ActionInvocation, type ActionProvider } from "@app/pluginSdk"
import i18n from "@app/i18n"
import { allowed, inventory, openWorkflow, type Key, type Workflow } from "../actionWorkflow"

function Icon({ className }: { className?: string }) {
  return (
    <svg className={className} aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8">
      <circle cx="12" cy="12" r="9" />
      <path d="M12 6v8m0 2v2" />
    </svg>
  )
}

const flows: Partial<Record<Key, ActionCommand["flow"]>> = {
  copyId: "direct",
  copyLink: "direct",
  message: "form-confirmation",
  unlink: "form-confirmation",
  connect: "form-confirmation",
  promote: "form-confirmation",
  manage: "form-confirmation",
  request: "confirmation",
  followUp: "protected",
  reviewDecision: "protected",
  download: "picker"
}
function targetFor(key: Key, current?: string): ActionCommand["target"] {
  if (key === "file" || key === "related") return "global"
  if (key === "message" || key === "unlink") return "focus"
  return current === "incident" ? "current" : "explicit"
}
function workflow(key: Key, { context, targets }: ActionInvocation): Workflow {
  const account = context.account
  const target = targets[0]
  if (key === "message") return { key, account, focus: target }
  if (key === "unlink") return { key, account, focus: target, current: context.current }
  if (!target) return { key, account }
  const { type, id, revision } = target
  return { key, account, current: { type, id, revision } }
}
const translate = (key: string) => i18n.t("incidents:" + key)

async function handoff(key: Key, invocation: ActionInvocation) {
  const request = workflow(key, invocation)
  if (!(await allowed(request, invocation.signal))) return { status: "cancelled" as const, message: translate("unavailable") }
  if (invocation.signal.aborted) return { status: "cancelled" as const }
  openWorkflow(request)
  return { status: "handoff" as const }
}

export default {
  source: "server",
  commands(context) {
    return (Object.keys(inventory) as Key[]).map((key): ActionCommand => {
      const target = targetFor(key, context.current?.type)
      const common = {
        key,
        target,
        inventory: [inventory[key]],
        icon: Icon,
        aliases: [],
        group: translate(key === "message" ? "commands.messageGroup" : "commands.group"),
        label: translate("commands." + key),
        eligible: () =>
          target !== "focus" ||
          (key === "message" ? context.focus?.type === "incidentMessage" : context.focus?.type === "incidentLink" && context.current?.type === "incident")
      }
      const flow = flows[key] ?? "form"
      if (flow === "protected") return { ...common, flow, handoff: (invocation) => handoff(key, invocation) }
      return {
        ...common,
        flow,
        prepare: actionAdapter(
          () => null,
          async (invocation) => {
            if (key !== "copyId" && key !== "copyLink") return handoff(key, invocation)
            const request = workflow(key, invocation)
            const id = request.current?.id
            if (!id || !/^INC-[1-9]\d*$/.test(id) || !(await allowed(request, invocation.signal)))
              return { status: "cancelled", message: translate("unavailable") }
            invocation.signal.throwIfAborted()
            await navigator.clipboard.writeText(key === "copyId" ? id : new URL("/incidents/" + id + "?source=1", window.location.origin).href)
            return { status: "completed", message: i18n.t("common:copy.copied") }
          }
        )
      }
    })
  }
} satisfies ActionProvider
