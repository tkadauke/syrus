import type { ToolCardContext, ToolCardRenderer } from "@app/pluginToolCards"

// Cognition owns the outcome language returned by the server. Reusing that
// bounded text in the collapsed row keeps saved, draft, rejection, and
// confirmation states honest without teaching the UI a second status model.
function collapsedSummary(context: ToolCardContext) {
  const parsed = context.parsedResult as { content?: Array<{ text?: unknown }> } | null
  const text = parsed?.content?.find((item) => typeof item?.text === "string")?.text
  if (typeof text === "string" && text.trim()) return text.trim()

  return context.resultBody.trim() || null
}

const cognitionWriteMemoryToolCard: ToolCardRenderer = {
  toolName: "cognition_write_memory",
  collapsedSummary,
  renderExpanded: () => null
}

export default cognitionWriteMemoryToolCard
