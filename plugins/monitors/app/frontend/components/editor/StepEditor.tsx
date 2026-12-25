import { Button } from "@app/components/Button"
import { Form } from "@app/components/ui/Form"
import { useT } from "@app/hooks/useT"
import { ASSERTION_TYPES, STEP_TYPES } from "../../api/monitors"
import { emptyAssertion, emptyExtract, type AssertionDraft, type ExtractDraft, type StepDraft } from "./definitionDraft"

type Props = {
  step: StepDraft
  index: number
  phase: "steps" | "teardown"
  count: number
  onChange: (step: StepDraft) => void
  onMove: (direction: -1 | 1) => void
  onRemove: () => void
}

const EXTRACT_SOURCES = ["json", "body", "links", "url", "text", "expiry_days"]

// One step of a definition: its id and type, its config, its assertions and
// extracts. Config and an assertion's other fields are JSON; a script's source
// has a text area of its own so it reads as code.
export function StepEditor({ step, index, phase, count, onChange, onMove, onRemove }: Props) {
  const { t } = useT("monitors")
  const id = `${phase}-${step.key}`
  const set = (patch: Partial<StepDraft>) => onChange({ ...step, ...patch })

  function setType(type: string) {
    const wasScript = step.type === "script"
    const isScript = type === "script"
    set({ type, source: isScript ? (step.source ?? "") : wasScript ? null : step.source })
  }

  const setAssertion = (key: string, assertion: AssertionDraft) => set({ assertions: step.assertions.map((entry) => (entry.key === key ? assertion : entry)) })
  const setExtract = (key: string, extract: ExtractDraft) => set({ extracts: step.extracts.map((entry) => (entry.key === key ? extract : entry)) })

  return (
    <li
      aria-label={t("editor_step_aria", { number: index + 1 })}
      className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-4"
      data-step-key={step.key}
    >
      <div className="flex flex-wrap items-end gap-3">
        <Form.Field className="w-48" controlId={`${id}-id`}>
          <Form.Label>{t("editor_step_id")}</Form.Label>
          <Form.Input className="font-mono" onChange={(event) => set({ id: event.target.value })} value={step.id} />
        </Form.Field>
        <Form.Field className="w-40" controlId={`${id}-type`}>
          <Form.Label>{t("editor_step_type")}</Form.Label>
          <Form.Select onChange={(event) => setType(event.target.value)} value={step.type}>
            {STEP_TYPES.map((type) => (
              <option key={type} value={type}>
                {type}
              </option>
            ))}
          </Form.Select>
        </Form.Field>
        <div className="ml-auto flex gap-2">
          <Button disabled={index === 0} onClick={() => onMove(-1)} size="sm" variant="secondary">
            {t("editor_move_up")}
          </Button>
          <Button disabled={index === count - 1} onClick={() => onMove(1)} size="sm" variant="secondary">
            {t("editor_move_down")}
          </Button>
          <Button onClick={onRemove} size="sm" variant="secondary">
            {t("editor_remove_step")}
          </Button>
        </div>
      </div>

      <Form.Field controlId={`${id}-config`}>
        <Form.Label>{t("editor_step_config")}</Form.Label>
        <Form.Textarea className="font-mono text-xs" onChange={(event) => set({ configText: event.target.value })} rows={4} value={step.configText} />
        <Form.HelpText>{t("editor_step_config_help")}</Form.HelpText>
      </Form.Field>

      {step.source !== null ? (
        <Form.Field controlId={`${id}-source`}>
          <Form.Label>{t("editor_script_source")}</Form.Label>
          <Form.Textarea className="font-mono text-xs" onChange={(event) => set({ source: event.target.value })} rows={8} value={step.source} />
          <Form.HelpText>{t("editor_script_source_help")}</Form.HelpText>
        </Form.Field>
      ) : null}

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-text-primary">{t("section_assertions")}</legend>
        {step.assertions.map((assertion) => (
          <div className="space-y-2 rounded border border-border p-3" data-assertion-key={assertion.key} key={assertion.key}>
            <div className="flex flex-wrap items-end gap-3">
              <Form.Field className="w-44" controlId={`${id}-${assertion.key}-id`}>
                <Form.Label>{t("editor_assertion_id")}</Form.Label>
                <Form.Input
                  className="font-mono"
                  onChange={(event) => setAssertion(assertion.key, { ...assertion, id: event.target.value })}
                  value={assertion.id}
                />
              </Form.Field>
              <Form.Field className="w-44" controlId={`${id}-${assertion.key}-type`}>
                <Form.Label>{t("editor_assertion_type")}</Form.Label>
                <Form.Select
                  onChange={(event) => {
                    const type = event.target.value
                    setAssertion(assertion.key, { ...assertion, type, source: type === "script" ? (assertion.source ?? "") : null })
                  }}
                  value={assertion.type}
                >
                  {ASSERTION_TYPES.map((type) => (
                    <option key={type} value={type}>
                      {type}
                    </option>
                  ))}
                </Form.Select>
              </Form.Field>
              <Button onClick={() => set({ assertions: step.assertions.filter((entry) => entry.key !== assertion.key) })} size="sm" variant="secondary">
                {t("editor_remove_assertion")}
              </Button>
            </div>
            <Form.Field controlId={`${id}-${assertion.key}-fields`}>
              <Form.Label>{t("editor_assertion_fields")}</Form.Label>
              <Form.Textarea
                className="font-mono text-xs"
                onChange={(event) => setAssertion(assertion.key, { ...assertion, fieldsText: event.target.value })}
                rows={3}
                value={assertion.fieldsText}
              />
            </Form.Field>
            {assertion.source !== null ? (
              <Form.Field controlId={`${id}-${assertion.key}-source`}>
                <Form.Label>{t("editor_script_source")}</Form.Label>
                <Form.Textarea
                  className="font-mono text-xs"
                  onChange={(event) => setAssertion(assertion.key, { ...assertion, source: event.target.value })}
                  rows={5}
                  value={assertion.source}
                />
              </Form.Field>
            ) : null}
          </div>
        ))}
        <Button onClick={() => set({ assertions: [...step.assertions, emptyAssertion()] })} size="sm" variant="secondary">
          {t("editor_add_assertion")}
        </Button>
      </fieldset>

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-text-primary">{t("editor_extracts")}</legend>
        {step.extracts.map((extract) => (
          <div className="flex flex-wrap items-end gap-3" data-extract-key={extract.key} key={extract.key}>
            <Form.Field className="w-40" controlId={`${id}-${extract.key}-name`}>
              <Form.Label>{t("editor_extract_name")}</Form.Label>
              <Form.Input className="font-mono" onChange={(event) => setExtract(extract.key, { ...extract, name: event.target.value })} value={extract.name} />
            </Form.Field>
            <Form.Field className="w-36" controlId={`${id}-${extract.key}-source`}>
              <Form.Label>{t("editor_extract_source")}</Form.Label>
              <Form.Select onChange={(event) => setExtract(extract.key, { ...extract, source: event.target.value })} value={extract.source}>
                {EXTRACT_SOURCES.map((source) => (
                  <option key={source} value={source}>
                    {source}
                  </option>
                ))}
              </Form.Select>
            </Form.Field>
            <Form.Field className="w-48" controlId={`${id}-${extract.key}-path`}>
              <Form.Label>{t("editor_extract_path")}</Form.Label>
              <Form.Input className="font-mono" onChange={(event) => setExtract(extract.key, { ...extract, path: event.target.value })} value={extract.path} />
            </Form.Field>
            <Button onClick={() => set({ extracts: step.extracts.filter((entry) => entry.key !== extract.key) })} size="sm" variant="secondary">
              {t("editor_remove_extract")}
            </Button>
          </div>
        ))}
        <Button onClick={() => set({ extracts: [...step.extracts, emptyExtract()] })} size="sm" variant="secondary">
          {t("editor_add_extract")}
        </Button>
      </fieldset>
    </li>
  )
}
