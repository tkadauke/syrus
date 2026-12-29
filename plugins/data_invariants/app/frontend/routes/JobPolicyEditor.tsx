import { useState } from "react"
import { Button, Input, Select, Text, Textarea } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { Feedback, useAction } from "./Editor"

export type PolicyEditor = {
  repositories: { id: number; slug: string }[]
  settings: Record<string, number | string>
}

const outcomes = ["investigate", "prevent_future_instances", "repair_existing_instances", "prevent_and_repair"]
const evidence = { max_violations: [1, 50], max_evidence_bytes: [128, 16384] }
const thresholds = { confirmations: [1, 10000], minimum_age_seconds: [0, 31536000], cooldown_seconds: [1, 31536000], max_active_jobs: [1, 100] }

export function JobPolicyEditor({ id, initial, editor }: { id: number; initial: string; editor: PolicyEditor }) {
  const { t } = useT("data_invariants")
  const action = useAction()
  const [mode, setMode] = useState(initial)
  const limits = mode === "automatic" ? { ...evidence, ...thresholds } : evidence
  const choice = (name: string, options: string[]) => (
    <label>
      {t(name)}
      <Select required name={name} defaultValue={editor.settings[name] ?? ""}>
        <option value="">{t("choosePolicyValue")}</option>
        {options.map((value) => (
          <option key={value} value={value}>
            {t(value)}
          </option>
        ))}
      </Select>
    </label>
  )
  return (
    <form
      className="space-y-3"
      onSubmit={(event) => {
        event.preventDefault()
        const settings = Object.fromEntries(new FormData(event.currentTarget))
        const body = Object.fromEntries(
          Object.entries(settings).map(([key, value]) => [key, key === "repository_id" || Object.hasOwn(limits, key) ? Number(value) : value])
        )
        action.mutate({ path: "/rules/" + id + "/job_policy", body: { mode, settings: body } })
      }}
    >
      <label>
        {t("jobMode")}
        <Select value={mode} onChange={(event) => setMode(event.target.value)}>
          {["disabled", "manual", "automatic"].map((value) => (
            <option key={value} value={value}>
              {t(value)}
            </option>
          ))}
        </Select>
      </label>
      {mode !== "disabled" && (
        <>
          <Text muted>{t("policyHelp")}</Text>
          <div className="grid gap-3 sm:grid-cols-2">
            <label>
              {t("policyRepo")}
              <Select name="repository_id" required defaultValue={editor.settings.repository_id ?? ""}>
                <option value="">{t("choosePolicyValue")}</option>
                {editor.repositories.map((repo) => (
                  <option key={repo.id} value={repo.id}>
                    {repo.slug}
                  </option>
                ))}
              </Select>
            </label>
            {choice("requested_outcome", outcomes)}
            {mode === "automatic" && choice("grouping_key", ["rule", "violation"])}
            {Object.entries(limits).map(([key, [min, max]]) => (
              <label key={key}>
                {t(key)}
                <Input type="number" required name={key} min={min} max={max} defaultValue={editor.settings[key]} />
              </label>
            ))}
          </div>
          <label>
            {t("promptTemplate")}
            <Textarea required name="prompt_template" defaultValue={editor.settings.prompt_template} maxLength={4096} />
          </label>
          <Text muted>
            {t("templateHelp")} <code>{"{{rule}} · {{version}} · {{requested_outcome}}"}</code>
          </Text>
        </>
      )}
      <Button type="submit" disabled={action.isPending}>
        {t("savePolicy")}
      </Button>
      <Feedback action={action} />
    </form>
  )
}
