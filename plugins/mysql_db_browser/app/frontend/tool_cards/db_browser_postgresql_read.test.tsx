import { render, screen } from "@testing-library/react"
import { expect, it } from "vitest"
import { toolCardContextForExample } from "@app/pluginToolCards"
import card, { examples } from "./db_browser_postgresql_read"

it("renders positional PostgreSQL results and keeps SQL and bind values out of the argument summary", () => {
  const context = toolCardContextForExample(card.toolName, examples[0])
  render(card.renderExpanded(context))
  expect(screen.getByRole("columnheader", { name: "?column?" })).toBeInTheDocument()
  expect(card.argumentSummary?.({ operation: "query", profile_id: 4, sql: "SELECT $1", binds: ["private"] })).toBe("query · 4")
})
