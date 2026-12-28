import type { MonitorDefinition, MonitorEditSettings } from "../api/monitors"

// The editor holds a definition as a draft the operator can type into:
// structured fields where the shape is fixed, JSON text where it varies by
// step or assertion type. Building a definition parses that text; a part that
// does not parse is reported as a typed local error and nothing is sent.

export type AssertionDraft = { key: number; text: string }

export type StepDraft = {
  key: number
  id: string
  type: string
  enabled: boolean
  disabledReason: string
  disabledUntil: string
  configText: string
  // The source of a script step, edited as code rather than as a JSON string.
  source: string
  assertions: AssertionDraft[]
  extractsText: string
}

export type SettingsDraft = {
  interval_minutes: string
  after_deploy: boolean
  alert_policy: string
  notificationChannels: string
  product_regression_handling: string
}

export type Draft = {
  name: string
  targetId: string
  settings: SettingsDraft
  steps: StepDraft[]
  teardown: StepDraft[]
  modulesText: string
  variablesText: string
}

// Where a part of the draft that did not parse sits.
export type LocalError = {
  phase: "steps" | "teardown" | "definition"
  stepId?: string
  part: "config" | "assertion" | "extracts" | "modules" | "variables" | "settings"
  index?: number
}

export type Built = { definition: MonitorDefinition; settings: MonitorEditSettings; errors: LocalError[] }

let counter = 0
export const nextKey = () => ++counter

export function emptyStep(id: string, type = "http"): StepDraft {
  return { key: nextKey(), id, type, enabled: true, disabledReason: "", disabledUntil: "", configText: "{}", source: "", assertions: [], extractsText: "[]" }
}

export function stepFrom(step: Record<string, unknown>): StepDraft {
  const config = { ...((step.config as Record<string, unknown> | null | undefined) ?? {}) }
  const source = step.type === "script" && typeof config.source === "string" ? config.source : ""
  if (source) delete config.source
  return {
    key: nextKey(),
    id: String(step.id ?? ""),
    type: String(step.type ?? "http"),
    enabled: step.enabled !== false,
    disabledReason: typeof step.disabled_reason === "string" ? step.disabled_reason : "",
    disabledUntil: typeof step.disabled_until === "string" ? step.disabled_until : "",
    configText: JSON.stringify(config, null, 2),
    source,
    assertions: (Array.isArray(step.assertions) ? step.assertions : []).map((assertion) => ({ key: nextKey(), text: JSON.stringify(assertion, null, 2) })),
    extractsText: JSON.stringify(Array.isArray(step.extracts) ? step.extracts : [], null, 2)
  }
}

export function settingsFrom(settings: MonitorEditSettings): SettingsDraft {
  return {
    interval_minutes: String(settings.interval_minutes),
    after_deploy: settings.after_deploy,
    alert_policy: settings.alert_policy,
    notificationChannels: settings.notification_channels.join(", "),
    product_regression_handling: settings.product_regression_handling
  }
}

export function draftFrom(args: { name: string; targetId: number | string; settings: MonitorEditSettings; definition: MonitorDefinition | null }): Draft {
  const { definition } = args
  return {
    name: args.name,
    targetId: String(args.targetId),
    settings: settingsFrom(args.settings),
    steps: (definition?.steps ?? []).map(stepFrom),
    teardown: (definition?.teardown ?? []).map(stepFrom),
    modulesText: JSON.stringify(definition?.modules ?? [], null, 2),
    variablesText: JSON.stringify(definition?.variables ?? {}, null, 2)
  }
}

function parse(text: string): { ok: true; value: unknown } | { ok: false } {
  try {
    return { ok: true, value: JSON.parse(text.trim() === "" ? "null" : text) }
  } catch {
    // handled-error-expected: text the operator is typing is often not JSON yet; the draft reports the part as a local error and sends nothing.
    return { ok: false }
  }
}

function buildStep(step: StepDraft, phase: "steps" | "teardown", errors: LocalError[]): Record<string, unknown> {
  const built: Record<string, unknown> = { id: step.id, type: step.type }

  const config = parse(step.configText)
  if (!config.ok || typeof config.value !== "object" || config.value === null || Array.isArray(config.value)) {
    errors.push({ phase, stepId: step.id, part: "config" })
  } else {
    built.config = step.type === "script" && step.source !== "" ? { ...config.value, source: step.source } : config.value
  }

  built.assertions = step.assertions.flatMap((assertion, index) => {
    const parsed = parse(assertion.text)
    if (parsed.ok && typeof parsed.value === "object" && parsed.value !== null && !Array.isArray(parsed.value)) return [parsed.value]
    errors.push({ phase, stepId: step.id, part: "assertion", index })
    return []
  })

  const extracts = parse(step.extractsText)
  if (extracts.ok && (extracts.value === null || Array.isArray(extracts.value))) built.extracts = extracts.value ?? []
  else errors.push({ phase, stepId: step.id, part: "extracts" })

  if (!step.enabled) {
    built.enabled = false
    if (step.disabledReason) built.disabled_reason = step.disabledReason
    if (step.disabledUntil) built.disabled_until = step.disabledUntil
  }
  return built
}

export function buildDefinition(draft: Draft): { definition: MonitorDefinition; errors: LocalError[] } {
  const errors: LocalError[] = []
  const modules = parse(draft.modulesText)
  if (!modules.ok || (modules.value !== null && !Array.isArray(modules.value))) errors.push({ phase: "definition", part: "modules" })
  const variables = parse(draft.variablesText)
  if (!variables.ok || (variables.value !== null && (typeof variables.value !== "object" || Array.isArray(variables.value)))) {
    errors.push({ phase: "definition", part: "variables" })
  }

  return {
    definition: {
      steps: draft.steps.map((step) => buildStep(step, "steps", errors)),
      teardown: draft.teardown.map((step) => buildStep(step, "teardown", errors)),
      modules: modules.ok ? ((modules.value as Array<Record<string, unknown>> | null) ?? []) : [],
      variables: variables.ok ? ((variables.value as Record<string, unknown> | null) ?? {}) : {}
    },
    errors
  }
}

export function buildSettings(draft: Draft, errors: LocalError[]): MonitorEditSettings {
  const interval = Number(draft.settings.interval_minutes)
  if (draft.settings.interval_minutes.trim() === "" || !Number.isInteger(interval)) errors.push({ phase: "definition", part: "settings" })
  return {
    interval_minutes: interval,
    after_deploy: draft.settings.after_deploy,
    alert_policy: draft.settings.alert_policy,
    notification_channels: draft.settings.notificationChannels
      .split(",")
      .map((channel) => channel.trim())
      .filter(Boolean),
    product_regression_handling: draft.settings.product_regression_handling
  }
}

export function build(draft: Draft): Built {
  const { definition, errors } = buildDefinition(draft)
  return { definition, settings: buildSettings(draft, errors), errors }
}

// The same definition has the same key; any change to it has a different one.
// A dry run is only valid for the key it was started with.
export function definitionKey(targetId: string, definition: MonitorDefinition) {
  return `${targetId}:${JSON.stringify(definition)}`
}

// The first free step id of the form step_1, step_2, …
export function freshStepId(draft: Draft) {
  const taken = new Set([...draft.steps, ...draft.teardown].map((step) => step.id))
  let index = taken.size + 1
  while (taken.has(`step_${index}`)) index += 1
  return `step_${index}`
}

export function freshAssertionId(step: StepDraft) {
  const taken = new Set(
    step.assertions.map((assertion) => {
      const parsed = parse(assertion.text)
      return parsed.ok && parsed.value && typeof parsed.value === "object" ? String((parsed.value as Record<string, unknown>).id ?? "") : ""
    })
  )
  let index = taken.size + 1
  while (taken.has(`check_${index}`)) index += 1
  return `check_${index}`
}
