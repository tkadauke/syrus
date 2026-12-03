import type { ToolCardContext, ToolCardExample, ToolCardRenderer } from "@app/pluginToolCards"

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

export const examples: ToolCardExample[] = [
  {
    id: "saved",
    label: "Saved memory",
    input: { content: "I have six dogs", project_key: "pets" },
    parsedResult: { content: [{ type: "text", text: "Saved to Cognition.", status: "saved" }] },
    sourceType: "generic"
  },
  {
    id: "drafted",
    label: "Drafted memory",
    input: { content: "Prefer concise release notes" },
    parsedResult: { content: [{ type: "text", text: "Cognition created a draft; the memory has not been approved or saved.", status: "drafted" }] },
    sourceType: "generic"
  },
  {
    id: "pending_confirmation",
    label: "Pending Cognition confirmation",
    input: { content: "Use the staging environment for demos" },
    parsedResult: {
      content: [{ type: "text", text: "Cognition requires additional confirmation; the memory has not been saved.", status: "pending_confirmation" }]
    },
    sourceType: "generic"
  },
  {
    id: "rejected",
    label: "Rejected memory",
    input: { content: "Store this proposed preference" },
    parsedResult: { content: [{ type: "text", text: "Cognition rejected the memory; it was not saved." }], isError: true },
    resultError: true,
    sourceType: "generic"
  }
]

export default cognitionWriteMemoryToolCard
