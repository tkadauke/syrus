import { render, screen } from "@testing-library/react"
import { expect, it } from "vitest"
import i18n from "@app/i18n"
import { ToolGroup } from "@app/routes/chat/MessageCards"
import { toolResultPresentation } from "@app/routes/chat/toolRendering"

it("shows the localized PostgreSQL row count on first load without rebuilding the chat stream", async () => {
  const namespace = "mysql_db_browser"
  const language = i18n.language
  const bundle = i18n.getResourceBundle(language, namespace)
  const backend = i18n.services.backendConnector as unknown as { state: Record<string, number> }
  i18n.removeResourceBundle(language, namespace)
  delete backend.state[`${language}|${namespace}`]

  try {
    const name = "postgresql_read"
    const result = { available: true, columns: ["id"], rows: [["1"], ["2"]], row_count: 2, read_only: true }
    const body = JSON.stringify(result)
    const presentation = toolResultPresentation(name, body)
    render(
      <ToolGroup
        item={{
          type: "tool_group",
          tool: name,
          calls: [
            {
              message_id: 1,
              tool_name: name,
              raw_name: name,
              display_label: "PostgreSQL",
              progress_label: "Running",
              detail: "",
              raw_payload: { action: "query" },
              result_body: body,
              result_json: result,
              result_error: false,
              result_kind: presentation.kind,
              result_summary: presentation.summary
            }
          ]
        }}
      />
    )
    expect(await screen.findByTestId("tool-group-preview")).toHaveTextContent(/^2 rows$/)
  } finally {
    i18n.addResourceBundle(language, namespace, bundle, true, true)
  }
})
