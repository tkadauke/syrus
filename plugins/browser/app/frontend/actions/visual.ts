import { postJson } from "@app/api/client"
import { EnqueueIcon } from "@app/components/EnqueueIcon"
import i18n from "@app/i18n"
import { actionAdapter, type ActionProvider } from "@app/pluginSdk"

const workflows = [
  [151, "visual_review"],
  [152, "visual_diff"]
] as const

export default {
  source: "server",
  commands(context) {
    return workflows.map(([id, path]) => ({
      key: "run_" + path,
      inventory: [id],
      group: i18n.t("browser:review_group"),
      label: i18n.t("browser:run_" + path),
      aliases: [],
      icon: EnqueueIcon,
      target: context.focus?.type === "job" ? "focus" : context.current?.type === "job" ? "current" : "explicit",
      flow: "confirmation",
      eligible: (scope) => scope.plugins.includes("browser"),
      prepare: actionAdapter(
        () => null,
        async ({ context, targets: [target], signal }) => {
          if (target.type !== "job" || !/^[1-9]\d*$/.test(target.id)) throw new TypeError()
          const result = await postJson<{ message: string }>(
            `/api/v1/app/jobs/${target.id}/${path}`,
            {
              review_action: { account: context.account, type: target.type, id: target.id, revision: target.revision, provider: "browser.visual" }
            },
            signal
          )
          return { status: "completed", message: result.message, invalidate: ["jobs"] }
        }
      )
    }))
  }
} satisfies ActionProvider
