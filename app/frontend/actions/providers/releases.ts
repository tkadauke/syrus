import { stagePluginArchive } from "../../api/adminPlugins"
import { postJson } from "../../api/client"
import { operations, reviewRelease } from "../../api/releaseOperations"
import { reconcileRuntimeImages, runtimeImageAuditExportPath } from "../../api/runtimeImages"
import { GearIcon } from "../../components/GearIcon"
import i18n from "../../i18n"
import { routePrefix, withRoutePrefix } from "../../lib/routing"
import type { Command, Invocation, Presentation, Provider, Result } from "../types"

const strings = (key: string) => i18n.t("admin:releaseActions." + key)
type Run = (request: Invocation, input: unknown) => Promise<unknown>

function execute(path: string): Run {
  return ({ context, targets, signal }) => postJson(operations + path, { account: context.account, target: targets[0] }, signal)
}

function chooseArchive(signal: AbortSignal) {
  return new Promise<File | undefined>((resolve) => {
    const picker = document.createElement("input")
    picker.type = "file"
    picker.accept = ".gz,.tgz,.tar.gz"
    picker.setAttribute("aria-label", strings("archive"))
    picker.onchange = () => resolve(picker.files?.[0])
    picker.oncancel = () => resolve(undefined)
    signal.addEventListener("abort", () => resolve(undefined), { once: true })
    picker.click()
  })
}

async function install({ signal }: Invocation, input: unknown) {
  const archive = input instanceof File ? input : await chooseArchive(signal)
  if (!archive || signal.aborted) return false
  await stagePluginArchive(archive)
  return true
}

function download(path: string): Run {
  return async ({ signal }) => {
    const response = await fetch(path, { credentials: "same-origin", signal, redirect: "error" })
    if (!response.ok || !response.headers.get("content-disposition")?.includes("attachment")) throw new Error(strings("failed"))
    const link = document.createElement("a")
    link.href = URL.createObjectURL(await response.blob())
    link.download = response.headers.get("content-disposition")?.match(/filename="([^"]+)"/)?.[1] ?? ""
    try {
      signal.throwIfAborted()
      link.click()
    } finally {
      const revoke = URL.revokeObjectURL.bind(URL)
      setTimeout(() => revoke(link.href), 1000)
    }
  }
}

function command(id: number, key: string, target: Presentation["target"], flow: Presentation["flow"] = "protected", run?: Run): Command {
  const plugin = id <= 672
  const presentation = {
    key,
    inventory: [id],
    group: strings(plugin ? "plugin" : "infrastructure"),
    label: strings(key),
    aliases: [],
    icon: GearIcon,
    target,
    eligible: () => true
  }
  if (flow === "protected") {
    return {
      ...presentation,
      flow,
      async handoff({ context, targets, signal }) {
        const selected = targets[0]
        const review = await reviewRelease(key, context.account, selected, signal)
        signal.throwIfAborted()
        const params = new URLSearchParams({ releaseAction: key, account: String(context.account) })
        if (selected) {
          params.set("type", selected.type)
          params.set("id", selected.id)
          params.set("revision", selected.revision)
        }
        const path =
          key === "configure" && review.name ? "/admin/plugins/" + encodeURIComponent(review.name) : plugin ? "/admin/plugins" : "/admin/runtime_images"
        window.location.assign(withRoutePrefix(path, routePrefix(context.route)) + "?" + params)
        return { status: "handoff" }
      }
    }
  }
  if (!run) throw new TypeError(key)
  return {
    ...presentation,
    flow,
    prepare: (request, input) => async (): Promise<Result> => {
      if ((await run(request, input)) === false) return { status: "cancelled" }
      return { status: "completed", invalidate: ["admin"] }
    }
  }
}

export default {
  source: "server",
  commands: ({ current }) => [
    command(657, "configure", current?.type === "plugin" ? "current" : "explicit"),
    command(658, "clearQuarantine", "explicit"),
    command(659, "applyState", "global"),
    command(660, "addRegistry", "global"),
    command(661, "editRegistry", "explicit"),
    command(662, "removeRegistry", "explicit"),
    command(663, "stageInstallation", "global", "form", install),
    command(664, "stageRemoval", "explicit", "picker", execute("stage_removal")),
    command(665, "stageRelease", "explicit", "picker", execute("stage_release")),
    command(666, "confirmChanges", "explicit"),
    command(667, "discardChanges", "explicit", "confirmation", execute("discard_changes")),
    command(668, "deleteRelease", "explicit"),
    command(669, "publishRelease", "global"),
    command(670, "applyRelease", "global"),
    command(671, "exportLockfile", "global", "direct", download("/api/v1/app/admin/plugin_installer/lockfile")),
    command(672, "importLockfile", "global"),
    command(673, "reconcileImages", "global", "confirmation", reconcileRuntimeImages),
    command(674, "auditImages", "global", "direct", download(runtimeImageAuditExportPath)),
    command(675, "cancelBuild", "explicit", "confirmation", execute("cancel_build")),
    command(676, "publishWorker", "global"),
    command(677, "activate", "explicit"),
    command(678, "advance", "global"),
    command(679, "drain", "explicit"),
    command(680, "clearRollout", "explicit"),
    command(681, "forceTerminate", "explicit"),
    command(682, "promote", "explicit"),
    command(683, "rollback", "explicit"),
    command(684, "revoke", "explicit"),
    command(685, "support", "explicit")
  ]
} satisfies Provider
