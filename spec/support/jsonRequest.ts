import { expect } from "vitest"

// Scope the request to the action under test. A later action can write to
// the same endpoint, for example when showing a previously hidden link.
export function latestJsonRequest(fetchSpy: { mock: { calls: Parameters<typeof fetch>[] } }, method: string, path: string) {
  const request = fetchSpy.mock.calls.filter(([url, init]) => String(url) === path && init?.method === method).at(-1)?.[1]
  expect(request, `Expected a ${method} request to ${path}`).toBeDefined()
  return { ...request, body: JSON.parse(String(request?.body)) as Record<string, unknown> }
}
