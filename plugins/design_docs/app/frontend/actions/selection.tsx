import { selectionCommand } from "@app/actions/selectedText"
import i18n from "@app/i18n"
import { routePrefix } from "@app/lib/routing"
import type { ActionProvider } from "@app/pluginSdk"

export default {
  source: "browser",
  commands: () => [
    selectionCommand(725, "create", i18n.t("design_docs:create_selection"), async (text, navigate, request) => {
      navigate(routePrefix(request.context.route) + "/design_docs", { state: { selectedMarkdown: text } })
      return { status: "handoff" }
    })
  ]
} satisfies ActionProvider
