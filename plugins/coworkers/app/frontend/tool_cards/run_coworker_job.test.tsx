import { render, screen } from "@testing-library/react"
import { expect, it } from "vitest"
import type { ToolCardContext } from "@app/pluginToolCards"
import card from "./run_coworker_job"

const context: ToolCardContext = {
  toolName: "run_coworker_job",
  resultBody: "",
  resultError: false,
  input: { prompt: "Prepare the launch brief" },
  parsedResult: { job_slug: "JOB-42", workflow_slug: "WF-84", chat_slug: "CHAT-21" }
}

it("renders a human-readable receipt with canonical identifiers", () => {
  expect(card.collapsedSummary?.(context)).toBe("JOB-42 → CHAT-21")
  render(<>{card.renderExpanded(context)}</>)
  expect(screen.getByText("JOB-42")).toBeInTheDocument()
  expect(screen.getByText("WF-84")).toBeInTheDocument()
  expect(screen.getByText("CHAT-21")).toBeInTheDocument()
})
