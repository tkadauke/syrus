import type { DefinitionStep, ModuleUse, MonitorDefinition } from "../../api/monitors"

// The editor works on a draft: every field the operator types is text, so a
// half-typed JSON value never loses what was typed. #toDefinition turns a
// draft into the definition the rule service validates, and reports what could
// not be parsed as typed problems (a kind and where), never as messages.

export type AssertionDraft = { key: string; id: string; type: string; fieldsText: string; source: string | null }
export type ExtractDraft = { key: string; name: string; source: string; path: string }
export type StepDraft = {
  key: string
  id: string
  type: string
  configText: string
  source: string | null
  assertions: AssertionDraft[]
  extracts: ExtractDraft[]
  // Everything else the saved step carries (enabled state, disable reason and
  // expiry) passes through untouched; the controls change those, not the editor.
  passthrough: Record<string, unknown>
}
export type DefinitionDraft = {
  steps: StepDraft[]
  teardown: StepDraft[]
  variablesText: string
  modules: ModuleUse[]
}

export type DraftProblem = {
  kind: "invalid_json"
  where: "config" | "assertion" | "variables"
  stepId: string | null
  assertionId: string | null
}

let counter = 0
const nextKey = () => `draft-${(counter += 1)}`

const PASSTHROUGH_KEYS = ["enabled", "disabled_reason", "disabled_until"] as const

function pretty(value: unknown) {
  return Object.keys((value as Record<string, unknown>) ?? {}).length === 0 ? "" : JSON.stringify(value, null, 2)
}

function withoutSource(record: Record<string, unknown>) {
  const { source: _source, ...rest } = record
  return rest
}

function assertionDraft(assertion: Record<string, unknown>): AssertionDraft {
  const { id, type, ...fields } = assertion
  const isScript = type === "script"
  const source = isScript && typeof fields.source === "string" ? fields.source : null
  return {
    key: nextKey(),
    id: typeof id === "string" ? id : "",
    type: typeof type === "string" ? type : "status",
    fieldsText: pretty(isScript ? withoutSource(fields) : fields),
    source: isScript ? (source ?? "") : null
  }
}

function stepDraft(step: DefinitionStep): StepDraft {
  const config = (step.config ?? {}) as Record<string, unknown>
  const isScript = step.type === "script"
  const passthrough: Record<string, unknown> = {}
  for (const key of PASSTHROUGH_KEYS) if (key in step) passthrough[key] = step[key]
  return {
    key: nextKey(),
    id: step.id,
    type: step.type,
    configText: pretty(isScript ? withoutSource(config) : config),
    source: isScript ? (typeof config.source === "string" ? config.source : "") : null,
    assertions: (step.assertions ?? []).map(assertionDraft),
    extracts: (step.extracts ?? []).map((extract) => ({
      key: nextKey(),
      name: String(extract.name ?? ""),
      source: String(extract.source ?? ""),
      path: extract.path == null ? "" : String(extract.path)
    })),
    passthrough
  }
}

export function toDraft(definition: MonitorDefinition): DefinitionDraft {
  return {
    steps: (definition.steps ?? []).map(stepDraft),
    teardown: (definition.teardown ?? []).map(stepDraft),
    variablesText: pretty(definition.variables ?? {}),
    modules: definition.modules ?? []
  }
}

export function emptyStep(type = "http"): StepDraft {
  return { key: nextKey(), id: "", type, configText: "", source: type === "script" ? "" : null, assertions: [], extracts: [], passthrough: {} }
}

export function emptyAssertion(type = "status"): AssertionDraft {
  return { key: nextKey(), id: "", type, fieldsText: "", source: type === "script" ? "" : null }
}

export function emptyExtract(): ExtractDraft {
  return { key: nextKey(), name: "", source: "json", path: "" }
}

type Parsed = { ok: true; value: Record<string, unknown> } | { ok: false }

function parseObject(text: string): Parsed {
  if (text.trim() === "") return { ok: true, value: {} }
  try {
    const value: unknown = JSON.parse(text)
    return value !== null && typeof value === "object" && !Array.isArray(value) ? { ok: true, value: value as Record<string, unknown> } : { ok: false }
  } catch {
    // handled-error-expected: text that is not JSON is a typed problem the editor lists, not a failure.
    return { ok: false }
  }
}

function buildStep(draft: StepDraft, problems: DraftProblem[]): DefinitionStep {
  const config = parseObject(draft.configText)
  if (!config.ok) problems.push({ kind: "invalid_json", where: "config", stepId: draft.id, assertionId: null })

  const assertions = draft.assertions.map((assertion) => {
    const fields = parseObject(assertion.fieldsText)
    if (!fields.ok) problems.push({ kind: "invalid_json", where: "assertion", stepId: draft.id, assertionId: assertion.id })
    const built: Record<string, unknown> = { id: assertion.id, type: assertion.type, ...(fields.ok ? fields.value : {}) }
    if (assertion.source !== null) built.source = assertion.source
    return built
  })

  const configValue: Record<string, unknown> = config.ok ? { ...config.value } : {}
  if (draft.source !== null) configValue.source = draft.source

  return {
    id: draft.id,
    type: draft.type,
    config: configValue,
    assertions,
    extracts: draft.extracts.map((extract) => {
      const built: Record<string, unknown> = { name: extract.name, source: extract.source }
      if (extract.path.trim() !== "") built.path = extract.path
      return built
    }),
    ...draft.passthrough
  }
}

export type DraftResult = { definition: MonitorDefinition; problems: DraftProblem[] }

export function toDefinition(draft: DefinitionDraft): DraftResult {
  const problems: DraftProblem[] = []
  const variables = parseObject(draft.variablesText)
  if (!variables.ok) problems.push({ kind: "invalid_json", where: "variables", stepId: null, assertionId: null })

  const definition: MonitorDefinition = {
    steps: draft.steps.map((step) => buildStep(step, problems)),
    teardown: draft.teardown.map((step) => buildStep(step, problems)),
    modules: draft.modules,
    variables: (variables.ok ? variables.value : {}) as MonitorDefinition["variables"]
  }
  return { definition, problems }
}
