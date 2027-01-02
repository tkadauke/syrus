import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import test from "node:test"
import { renderMarkdown } from "./markdown.ts"

test("the Epic production requirement renders as copyable JSON that fits a phone", () => {
  const source = readFileSync(new URL("../src/content/docs/features.md", import.meta.url), "utf8")
  const html = renderMarkdown(source)
  const example = Array.from(html.matchAll(/<pre data-language="json"><code>([^<]+)<\/code><\/pre>/g))
    .find(match => match[1].includes("publish-api"))
  assert.ok(example, "Expected a fenced JSON example for the upstream Job")
  const json = example[1].replaceAll("&quot;", '"')
  assert.deepEqual(JSON.parse(json), {
    proposal_slug: "publish-api",
    satisfaction_mode: "deployment_stage",
    required_deployment_stage_name: "production"
  })
  // The 393px layout leaves 311px for code at about 8.3px per character.
  for (const line of json.split("\n")) assert.ok(line.length <= 37, line)
})

test("Actions descriptions render together as complete list items", () => {
  const source = readFileSync(new URL("../src/content/docs/features.md", import.meta.url), "utf8")
  const html = renderMarkdown(source)
  const list = Array.from(html.matchAll(/<ul>(.*?)<\/ul>/gs))
    .find(match => match[1].includes("<strong>Briefing</strong>"))
  assert.ok(list, "Expected a list of Actions")
  for (const group of ["Memory", "Insight", "Briefing", "Review note", "Main branch"]) {
    const item = list[1].split("</li>").find(text => text.includes(`<strong>${group}</strong>`))
    assert.ok(item, `Expected ${group} in the same Actions list`)
    assert.match(item, /\.$/, `${group} description ends mid-sentence`)
  }
})
