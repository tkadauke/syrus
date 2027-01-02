import { actionLabel } from "../chatTargets"
import { newChatDraft, quoteText } from "../newChatDraft"
import { selectionCommand } from "../selectedText"
import type { Provider } from "../types"

export default {
  source: "browser",
  commands: () => [
    selectionCommand(
      720,
      "copyText",
      actionLabel("copyText"),
      async (text) => {
        await navigator.clipboard.writeText(text)
        return { status: "completed" }
      },
      "direct"
    ),
    selectionCommand(721, "quoteNew", actionLabel("quoteNew"), (text, navigate, request) => newChatDraft(navigate, request, quoteText(text))),
    selectionCommand(722, "explain", actionLabel("explain"), (text, navigate, request) =>
      newChatDraft(navigate, request, actionLabel("explainPrompt") + "\n\n" + quoteText(text))
    )
  ]
} satisfies Provider
