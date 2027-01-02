import i18n from "../../i18n"
import { deleteJson, postJson } from "../../api/client"
import { recheckProviderAvailability, testClaudeCli, testCredential } from "../../api/credentials"
import { GearIcon } from "../../components/GearIcon"
import { isPasskeySupported } from "../../lib/passkey"
import { routePrefix } from "../../lib/routing"
import { adapter, type Command, type Context, type Invocation, type Provider, type Result, type Target } from "../types"

const t = (key: string) => i18n.t("settings:accountActions." + key)
const cancelled = () => ({ status: "cancelled" as const, message: t("unavailable") })

// A choice can outlive its row on the server. Resolve the same identity again
// before opening a screen or invoking an owner mutation.
async function available({ context, targets, signal, id }: Invocation) {
  const { account, route, focus } = context
  const command = id.split(".").pop()!
  const body = { account, route, current: context.current, focus, selection: [], provider: "core.account", command }
  const target = targets[0]
  if (!target || target.type === "tour") {
    const { rows } = await postJson<{ rows: { key: string; disabled: string | null }[] }>("/api/v1/app/actions/discover", body, signal)
    return !signal.aborted && rows.some((row) => row.key === command && !row.disabled)
  }
  const { rows } = await postJson<{ rows: Target[] }>("/api/v1/app/actions/lookup", { ...body, query: "@" + target.id }, signal)
  return !signal.aborted && rows.some((row) => row.id === target.id && row.type === target.type && row.revision === target.revision)
}

function presentation(n: number, key: string, target: Command["target"]) {
  return {
    key,
    inventory: [n],
    group: t(n < 488 ? "account" : "credentials"),
    label: t(key),
    aliases: [],
    icon: GearIcon,
    target,
    eligible: () => (key === "registerPasskey" && !isPasskeySupported() ? t("unsupported") : (true as const))
  }
}

function screen(n: number, key: string, path: string, target: Command["target"] = "global", form = false): Command {
  const open = async (request: Invocation) => {
    try {
      if (!(await available(request))) return cancelled()
      const id = request.targets[0]?.id
      const destination = path.replace(":id", encodeURIComponent(id ?? ""))
      const params = new URLSearchParams({ action: key })
      if (key === "clearCredential" || key === "testGemini") params.set("action_account", String(request.context.account))
      if (key === "clearCredential") params.set("action_revision", request.targets[0].revision)
      if (id) params.set("target", id)
      window.location.assign(routePrefix(request.context.route) + destination + "?" + params)
      return { status: "handoff" as const }
    } catch {
      // handled-error-expected: show a safe failure without forwarding credential or provider diagnostics.
      return cancelled()
    }
  }
  const row = presentation(n, key, target)
  return form ? { ...row, flow: "form", prepare: (request) => () => open(request) } : { ...row, flow: "protected", handoff: open }
}

function operation(
  n: number,
  key: string,
  flow: "confirmation" | "direct" | "picker",
  target: Command["target"],
  run: (request: Invocation) => Promise<Result>
): Command {
  return {
    ...presentation(n, key, target),
    flow,
    prepare: adapter(
      () => null,
      async (request) => {
        try {
          return (await available(request)) ? await run(request) : cancelled()
        } catch {
          // handled-error-expected: show a safe failure without forwarding credential or provider diagnostics.
          return cancelled()
        }
      }
    )
  }
}

function remove(n: number, key: string, path: string, cache: string): Command {
  return operation(n, key, "confirmation", "explicit", async ({ targets: [target], context }) => {
    const params = new URLSearchParams({ action_account: String(context.account), action_revision: target.revision, id: target.id })
    await deleteJson("/api/v1/app/" + path.replace(":id", encodeURIComponent(target.id)) + "?" + params)
    return { status: "completed", invalidate: [cache] }
  })
}

function probe(ok: boolean): Result {
  return { status: "completed", message: t(ok ? "passed" : "failed") }
}

export default {
  source: "server",
  commands: ({ current }: Context) => [
    screen(473, "security", "/profile"),
    screen(474, "registerPasskey", "/profile"),
    screen(475, "removePasskey", "/profile", "explicit"),
    screen(476, "timeZone", "/settings/preferences", "global", true),
    screen(477, "notifications", "/notifications/settings", "global", true),
    operation(478, "sendTest", "picker", "explicit", async ({ targets: [target], context }) => {
      const result = await postJson<{ delivered: number }>("/api/v1/app/mobile_devices/test_notification", {
        device_id: target.id,
        action_revision: target.revision,
        action_account: context.account
      })
      return probe(result.delivered > 0)
    }),
    remove(479, "unregister", "mobile_devices/unregister", "mobile_devices"),
    remove(480, "disconnectPlatform", "platform_identities/:id", "platform_identities"),
    screen(481, "linkPlatform", "/settings/connected_platforms", "explicit"),
    screen(482, "inputSources", "/repositories/:id/edit", current?.type === "repository" ? "current" : "explicit", true),
    operation(483, "resetTours", "confirmation", "global", async () => {
      await deleteJson("/api/v1/app/tours/reset")
      return { status: "completed", invalidate: ["bootstrap"] }
    }),
    operation(484, "dismissTour", "direct", "focus", async ({ targets }) => {
      await postJson("/api/v1/app/tours/dismiss", { tour_id: targets[0].id })
      return { status: "completed", invalidate: ["bootstrap"] }
    }),
    screen(485, "reorderSidebar", "/settings/preferences", "global", true),
    screen(486, "addDocument", "/documents", "global", true),
    remove(487, "removeDocument", "credentials/documents/:id", "personal-documents"),
    screen(488, "updateCredentials", "/credentials"),
    screen(489, "clearCredential", "/credentials", "explicit"),
    operation(490, "testCredential", "picker", "explicit", async ({ targets }) => probe((await testCredential(targets[0].id)).credential_test.ok)),
    screen(491, "testGithub", "/credentials"),
    screen(492, "testGemini", "/credentials"),
    operation(493, "testClaude", "direct", "global", async () => probe((await testClaudeCli()).credential_test.ok)),
    screen(494, "connectClaude", "/credentials"),
    screen(495, "connectCodex", "/credentials"),
    screen(496, "createToken", "/credentials"),
    screen(497, "rotateToken", "/credentials", "explicit"),
    screen(498, "revokeToken", "/credentials", "explicit"),
    operation(499, "recheck", "picker", "explicit", async ({ targets }) => {
      await recheckProviderAvailability(targets[0].id)
      return { status: "completed", invalidate: ["credentials", "me"] }
    }),
    screen(500, "override", "/settings/agent", "explicit"),
    screen(501, "createDesktop", "/credentials"),
    screen(502, "createBridge", "/credentials"),
    screen(503, "revokeBridge", "/credentials", "explicit")
  ]
} satisfies Provider
