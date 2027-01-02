import { selectionCommand } from "@app/actions/selectedText"
import i18n from "@app/i18n"
import { routePrefix } from "@app/lib/routing"
import type { ActionProvider } from "@app/pluginSdk"

export default {
  source: "browser",
  commands: () => [
    selectionCommand(
      723,
      "search",
      i18n.t("global_search:search_selection"),
      async (text, navigate, request) => {
        navigate(routePrefix(request.context.route) + "/search?" + new URLSearchParams({ query: text }))
        return { status: "handoff" }
      },
      "direct",
      (text) => text.trim().length >= 2 || i18n.t("global_search:min_chars")
    )
  ]
} satisfies ActionProvider
