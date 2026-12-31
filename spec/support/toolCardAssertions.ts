import { fireEvent, screen, within } from "@testing-library/react"
import { expect } from "vitest"

export function expectCatalogExamples(examples: readonly { id: string }[], requiredIds: string[]) {
  const ids = new Set<string>()
  for (const { id } of examples) {
    expect(id.trim(), "Catalog examples need a stable ID").not.toBe("")
    expect(ids.has(id), `Duplicate catalog example: ${id}`).toBe(false)
    ids.add(id)
  }
  for (const id of requiredIds) expect(ids, `Missing catalog example: ${id}`).toContain(id)
}

export function exampleById<T extends { id: string }>(examples: readonly T[], id: string): T {
  const example = examples.find((entry) => entry.id === id)
  if (!example) throw new Error(`Missing catalog example: ${id}`)
  return example
}

// Card fields can split a label and value across several inline elements.
export function expectCardField(label: string, value: string) {
  const fields = screen.queryAllByText((_, element) => {
    const text = element?.textContent?.trim().replace(/\s+/g, " ")
    return text === label + value || text === `${label} ${value}`
  })
  expect(fields, `Missing field "${label}" with value "${value}"`).not.toHaveLength(0)
}

// Several fields share the same disclosure label. Identify each by the dialog it opens.
export function expectExpandedPreviews(expected: Record<string, string>) {
  const missing = new Set(Object.keys(expected))
  for (const button of screen.getAllByRole("button", { name: "Show more" })) {
    fireEvent.click(button)
    const dialog = screen.getByRole("dialog")
    for (const name of missing) {
      if (screen.queryByRole("dialog", { name })) {
        expect(dialog).toHaveTextContent(expected[name])
        missing.delete(name)
        break
      }
    }
    fireEvent.click(within(dialog).getByRole("button", { name: "Close" }))
  }
  expect([...missing], "Missing full previews").toEqual([])
}
