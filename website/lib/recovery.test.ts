import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import test from "node:test"
import { renderMarkdown } from "./markdown.ts"

test("the recovery guide keeps the source retry warning and guidance in one list item", () => {
  const guide = readFileSync(new URL("../src/content/docs/scheduling-and-recovery.md", import.meta.url), "utf8")
  const item = renderMarkdown(guide).match(/<li><strong>Retry from source<\/strong>(.*?)<\/li>/)?.[1]
  assert.ok(item)
  assert.ok(item.includes("unpublished commits"))
  assert.ok(item.includes("guidance"))
})
