import { render, screen, within } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import type { SchemaErdPayload } from "@app/api/artifacts"
import { ErdDiagramRenderer } from "./ErdDiagramRenderer"

const usersTable: SchemaErdPayload["tables"][0] = {
  name: "users",
  columns: [
    { name: "id",         type: "integer" },
    { name: "email",      type: "string" },
    { name: "account_id", type: "integer" }
  ],
  indexes: [
    { name: "index_users_on_email", columns: ["email"], unique: true }
  ],
  foreign_keys: [
    { from_column: "account_id", to_table: "accounts", to_column: "id" }
  ]
}

const accountsTable: SchemaErdPayload["tables"][0] = {
  name: "accounts",
  columns: [
    { name: "id",   type: "integer" },
    { name: "name", type: "string" }
  ],
  indexes: [],
  foreign_keys: []
}

describe("ErdDiagramRenderer", () => {
  it("renders a table box for each table in the payload", () => {
    render(<ErdDiagramRenderer payload={{ tables: [usersTable, accountsTable] }} />)

    expect(screen.getByText("users")).toBeInTheDocument()
    expect(screen.getByText("accounts")).toBeInTheDocument()
  })

  it("renders all column names and types", () => {
    render(<ErdDiagramRenderer payload={{ tables: [usersTable] }} />)

    for (const column of usersTable.columns) {
      const row = screen.getByRole("row", { name: new RegExp(`^${column.name}\\b`) })
      expect(within(row).getByRole("cell", { name: column.type })).toBeVisible()
    }
  })

  it("keeps table boxes intrinsically wide so artifact chrome can scroll them horizontally", () => {
    const wideTable = {
      ...usersTable,
      name: "credential_store_credential_access_events",
      columns: [{ name: "credential_store_credential_access_event_metadata", type: "json" }]
    }
    const { container } = render(<ErdDiagramRenderer payload={{ tables: [wideTable] }} />)
    const tableBox = screen.getByText(wideTable.name).parentElement

    expect(container.firstElementChild).toHaveClass("min-w-0", "flex-wrap")
    expect(container.firstElementChild).not.toHaveClass("min-w-max")
    expect(tableBox).toHaveClass("w-max", "min-w-[200px]")
    expect(screen.getByText(wideTable.name)).toHaveClass("whitespace-nowrap")
    expect(screen.getByText("credential_store_credential_access_event_metadata")).toHaveClass("whitespace-nowrap")
  })

  it("keeps multi-table ERD artifacts wrappable instead of making the whole schema a max-content strip", () => {
    const { container } = render(<ErdDiagramRenderer payload={{ tables: [usersTable, accountsTable] }} />)

    expect(container.firstElementChild).toHaveClass("min-w-0", "flex-wrap")
    expect(container.firstElementChild).not.toHaveClass("min-w-max")
  })

  it("renders an FK arrow indicator on the FK source column", () => {
    render(<ErdDiagramRenderer payload={{ tables: [usersTable] }} />)

    expect(screen.getByRole("cell", { name: /account_id/ })).toHaveTextContent("↗")
  })

  it("does not render FK indicators on non-FK columns", () => {
    render(<ErdDiagramRenderer payload={{ tables: [usersTable] }} />)

    expect(screen.getByRole("cell", { name: /email/ })).not.toHaveTextContent("↗")
  })

  it("renders FK references with to_table and to_column", () => {
    render(<ErdDiagramRenderer payload={{ tables: [usersTable] }} />)

    expect(screen.getByText(/accounts\.id/)).toBeInTheDocument()
  })

  it("renders index information", () => {
    render(<ErdDiagramRenderer payload={{ tables: [usersTable] }} />)

    expect(screen.getByText(/unique.*idx.*email|idx.*email.*unique/i)).toBeInTheDocument()
  })

  it("renders malformed index records without column arrays", () => {
    const payload = {
      tables: [
        {
          name: "users",
          columns: [{ name: "id", type: "integer" }],
          indexes: [{ name: "index_users_on_email", unique: true }]
        }
      ]
    } as SchemaErdPayload

    render(<ErdDiagramRenderer payload={payload} />)

    expect(screen.getByText(/unique idx: index_users_on_email/i)).toBeInTheDocument()
  })

  it("renders an empty-state message when there are no tables", () => {
    render(<ErdDiagramRenderer payload={{ tables: [] }} />)

    expect(screen.getByText(/no tables found/i)).toBeInTheDocument()
  })

  it("handles tables with no foreign keys or indexes", () => {
    const simple: SchemaErdPayload = {
      tables: [{ name: "things", columns: [{ name: "id", type: "integer" }] }]
    }
    render(<ErdDiagramRenderer payload={simple} />)

    expect(screen.getByText("things")).toBeInTheDocument()
    expect(screen.getByText("id")).toBeInTheDocument()
  })
})
