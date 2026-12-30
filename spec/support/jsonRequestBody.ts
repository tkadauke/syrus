import { expect } from "vitest"

// Match the fields under test even if the client adds metadata or reorders keys.
export function jsonRequestBody(fields: Record<string, unknown>) {
  return {
    fields,
    asymmetricMatch(body: unknown) {
      if (typeof body !== "string") return false
      try {
        return expect.objectContaining(fields).asymmetricMatch(JSON.parse(body))
      } catch {
        return false
      }
    },
    toString: () => `JSON body containing ${JSON.stringify(fields)}`
  }
}
