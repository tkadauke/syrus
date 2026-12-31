import assert from "node:assert/strict"
import test from "node:test"
import { marketingFor } from "./marketing.ts"
import { controlPlaneFor } from "./control-plane-copy.ts"

test("publishes complete English and German marketing dictionaries", () => {
  function sections(locale: "en" | "de") {
    const copy = marketingFor(locale)
    const control = controlPlaneFor(locale)
    return {
      steps: copy.workflow.steps, features: copy.features.items, entries: copy.entries.items,
      jobs: copy.screenshot.jobs, links: copy.demo.links, cards: control.cards, loop: control.loop
    }
  }

  const english = sections("en")
  const german = sections("de")
  for (const key of Object.keys(english) as Array<keyof typeof english>) {
    assert.ok(english[key].length > 0, key)
    assert.equal(german[key].length, english[key].length, key)
    for (const [index, entry] of english[key].entries()) {
      const translated = german[key][index]
      assert.deepEqual(Object.keys(translated).sort(), Object.keys(entry).sort(), key + " item " + index)
      for (const item of [entry, translated]) {
        for (const [field, value] of Object.entries(item)) {
          if (typeof value === "string") assert.ok(value.trim(), key + " item " + index + " " + field)
        }
      }
    }
  }
})

test("German copy uses the approved register and domain terminology", () => {
  const serialized = JSON.stringify({ marketing: marketingFor("de"), controlPlane: controlPlaneFor("de") })
  assert.doesNotMatch(serialized, /\b(Ihnen|Ihr(?:e|en|er|em)?)\b/)
  assert.match(serialized, /\bdu\b/i)
  assert.match(serialized, /\bJobs\b/)
  assert.match(serialized, /\bWorkflows\b/)
  assert.match(serialized, /\bEpics\b/)
  assert.match(serialized, /\bLäufe\b/)
  assert.doesNotMatch(serialized, /\bRuns\b/)
})

test("refuses unpublished Latin marketing content", () => {
  assert.throws(() => marketingFor("la"), Error)
  assert.throws(() => controlPlaneFor("la"), Error)
})
