import { Button } from "@app/components/Button"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import { freshAssertionId, nextKey, type Draft, type StepDraft } from "./editorDraft"

type Props = {
  step: StepDraft
  draft: Draft
  phase: "steps" | "teardown"
  stepTypes: string[]
  assertionTypes: string[]
  onChange: (step: StepDraft) => void
  onRemove: () => void
  onMove: (offset: -1 | 1) => void
}

const mono = "font-mono text-xs"

// One step of the definition: its id, type, enabled state, config, assertions,
// extracts and (for a script step) its TypeScript source. Config, assertions
// and extracts are typed as JSON because their shape depends on the type; the
// server validates every part and answers with typed refusals at a path.
export function StepEditor({ step, phase, stepTypes, assertionTypes, onChange, onRemove, onMove }: Props) {
  const { t } = useT("monitors")
  const patch = (changes: Partial<StepDraft>) => onChange({ ...step, ...changes })
  const label = (name: string) => `${name} (${step.id})`

  function addAssertion(type: string) {
    const id = freshAssertionId(step)
    patch({ assertions: [...step.assertions, { key: nextKey(), text: JSON.stringify({ id, type }, null, 2) }] })
  }

  return (
    <li className="space-y-3 rounded-[var(--radius-panel)] border border-border bg-surface p-4" data-editor-step={step.id} data-phase={phase}>
      <div className="flex flex-wrap items-end gap-3">
        <label className="min-w-40 flex-1 space-y-1 text-sm">
          <span className="text-text-muted">{t("editor_step_id")}</span>
          <Input aria-label={label(t("editor_step_id"))} onChange={(event) => patch({ id: event.target.value })} value={step.id} />
        </label>
        <label className="space-y-1 text-sm">
          <span className="text-text-muted">{t("editor_step_type")}</span>
          <Select aria-label={label(t("editor_step_type"))} fullWidth={false} onChange={(event) => patch({ type: event.target.value })} value={step.type}>
            {stepTypes.map((type) => (
              <option key={type} value={type}>
                {type}
              </option>
            ))}
          </Select>
        </label>
        <div className="flex gap-2">
          <Button aria-label={label(t("editor_move_up"))} onClick={() => onMove(-1)} size="sm" type="button" variant="secondary">
            ↑
          </Button>
          <Button aria-label={label(t("editor_move_down"))} onClick={() => onMove(1)} size="sm" type="button" variant="secondary">
            ↓
          </Button>
          <Button aria-label={label(t("editor_remove_step"))} onClick={onRemove} size="sm" type="button" variant="secondary">
            {t("editor_remove_step")}
          </Button>
        </div>
      </div>

      <Checkbox checked={step.enabled} label={t("editor_step_enabled")} onChange={(event) => patch({ enabled: event.target.checked })} />
      {!step.enabled ? (
        <div className="grid gap-3 sm:grid-cols-2">
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("disable_reason")}</span>
            <Input aria-label={label(t("disable_reason"))} onChange={(event) => patch({ disabledReason: event.target.value })} value={step.disabledReason} />
          </label>
          <label className="space-y-1 text-sm">
            <span className="text-text-muted">{t("disable_until_iso")}</span>
            <Input
              aria-label={label(t("disable_until_iso"))}
              onChange={(event) => patch({ disabledUntil: event.target.value })}
              placeholder={t("disable_until_placeholder")}
              value={step.disabledUntil}
            />
          </label>
        </div>
      ) : null}

      <label className="block space-y-1 text-sm">
        <span className="text-text-muted">{t("editor_step_config")}</span>
        <Textarea
          aria-label={label(t("editor_step_config"))}
          className={mono}
          onChange={(event) => patch({ configText: event.target.value })}
          rows={5}
          spellCheck={false}
          value={step.configText}
        />
      </label>

      {step.type === "script" ? (
        <label className="block space-y-1 text-sm">
          <span className="text-text-muted">{t("editor_step_source")}</span>
          <Textarea
            aria-label={label(t("editor_step_source"))}
            className={mono}
            onChange={(event) => patch({ source: event.target.value })}
            rows={10}
            spellCheck={false}
            value={step.source}
          />
        </label>
      ) : null}

      <fieldset className="space-y-2">
        <legend className="text-sm text-text-muted">{t("section_assertions")}</legend>
        {step.assertions.length === 0 ? <p className="text-xs text-text-muted">{t("no_assertions")}</p> : null}
        {step.assertions.map((assertion, index) => (
          <div className="flex items-start gap-2" key={assertion.key}>
            <Textarea
              aria-label={t("editor_assertion_aria", { number: index + 1, step: step.id })}
              className={mono}
              onChange={(event) =>
                patch({
                  assertions: step.assertions.map((candidate) => (candidate.key === assertion.key ? { ...candidate, text: event.target.value } : candidate))
                })
              }
              rows={4}
              spellCheck={false}
              value={assertion.text}
            />
            <Button
              aria-label={t("editor_remove_assertion_aria", { number: index + 1, step: step.id })}
              onClick={() => patch({ assertions: step.assertions.filter((candidate) => candidate.key !== assertion.key) })}
              size="sm"
              type="button"
              variant="secondary"
            >
              {t("editor_remove")}
            </Button>
          </div>
        ))}
        <Select
          aria-label={label(t("editor_add_assertion"))}
          fullWidth={false}
          onChange={(event) => {
            if (event.target.value) addAssertion(event.target.value)
          }}
          value=""
        >
          <option value="">{t("editor_add_assertion")}</option>
          {assertionTypes.map((type) => (
            <option key={type} value={type}>
              {type}
            </option>
          ))}
        </Select>
      </fieldset>

      <label className="block space-y-1 text-sm">
        <span className="text-text-muted">{t("editor_step_extracts")}</span>
        <Textarea
          aria-label={label(t("editor_step_extracts"))}
          className={mono}
          onChange={(event) => patch({ extractsText: event.target.value })}
          rows={3}
          spellCheck={false}
          value={step.extractsText}
        />
      </label>
    </li>
  )
}
