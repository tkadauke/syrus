import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useEffect, useState, type FormEvent, type ReactNode } from "react"
import { Link } from "react-router-dom"
import { fetchEnvironmentPolicy, updateEnvironmentPolicy, type EnvironmentPolicy as Policy } from "../api/environmentPolicy"
import { Button } from "../components/Button"
import { Checkbox } from "../components/Checkbox"
import { Input } from "../components/Input"
import { Select } from "../components/Select"
import { NoticeToast } from "../components/NoticeToast"
import { PageHeading, SectionHeading } from "../components/Heading"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"

const queryKey = ["admin", "environment_policy"] as const
const severityNames = ["critical", "high", "medium", "low", "unknown"] as const

export function EnvironmentPolicy() {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const query = useQuery({ queryKey, queryFn: fetchEnvironmentPolicy })
  const [policy, setPolicy] = useState<Policy | null>(null)
  const [notice, setNotice] = useState<string | null>(null)
  useEffect(() => {
    if (query.data) setPolicy(query.data.policy)
  }, [query.data])
  const save = useMutation({
    mutationFn: (value: Policy) => updateEnvironmentPolicy(value),
    onSuccess: (data) => {
      queryClient.setQueryData(queryKey, data)
      setPolicy(data.policy)
      setNotice(data.message || t("environment_policy.updated"))
    }
  })
  const submit = (event: FormEvent) => {
    event.preventDefault()
    setNotice(null)
    if (policy) save.mutate(policy)
  }
  const number = (section: "builder" | "base" | "cache", key: string, value: string) => {
    if (policy) setPolicy({ ...policy, [section]: { ...policy[section], [key]: Number(value) } })
  }

  return (
    <main aria-label={t("aria_environment_policy")} className="mx-auto max-w-6xl space-y-6 p-6">
      <header className="border-b border-border pb-4">
        <p className="text-xs font-medium uppercase text-text-secondary">{t("section_label")}</p>
        <PageHeading className="mt-1">{t("environment_policy.heading")}</PageHeading>
      </header>
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {query.isPending ? <p>{t("environment_policy.loading")}</p> : null}
      {query.isError ? (
        <p className="text-danger" role="alert">
          {errorMessage(query.error, t("environment_policy.error_load"))}
        </p>
      ) : null}
      {query.data && policy ? (
        <form className="space-y-6" onSubmit={submit}>
          <Card heading={t("environment_policy.registry_heading")} help={t("environment_policy.registry_secret_help")}>
            <p className="text-sm text-text-primary">
              {query.data.registry.configured
                ? `${query.data.registry.url}/${query.data.registry.repository_prefix}`
                : t("environment_policy.registry_unconfigured")}
            </p>
            {query.data.registry.configured ? (
              <p className="mt-1 text-xs text-text-secondary">
                {t("environment_policy.registry_security", { mode: query.data.registry.secure ? "HTTPS" : "HTTP" })}
              </p>
            ) : null}
          </Card>
          <Card heading={t("environment_policy.builder_heading")} help={t("environment_policy.builder_help")}>
            <Fields>
              {Object.entries(policy.builder).map(([key, value]) => (
                <NumberField
                  key={key}
                  field={key}
                  label={t(`environment_policy.fields.${key}`)}
                  onChange={(next) => number("builder", key, next)}
                  step={key === "cpus" ? "0.1" : "1"}
                  value={value}
                />
              ))}
            </Fields>
          </Card>
          <Card heading={t("environment_policy.network_heading")} help={t("environment_policy.network_help")}>
            <Link className="text-sm font-medium text-brand hover:underline" to={query.data.network_rules_path}>
              {t("environment_policy.network_link")}
            </Link>
          </Card>
          <Card heading={t("environment_policy.verification_heading")} help={t("environment_policy.verification_help")}>
            <fieldset data-setting="policy-blocked_severities">
              <legend className="text-sm font-medium text-text-primary">{t("environment_policy.fields.blocked_severities")}</legend>
              <div className="mt-2 flex flex-wrap gap-4">
                {severityNames.map((severity) => (
                  <Checkbox
                    data-setting={`policy-severity-${severity}`}
                    checked={policy.verification.blocked_severities.includes(severity)}
                    key={severity}
                    label={t(`environment_policy.severities.${severity}`)}
                    onChange={(event) =>
                      setPolicy({
                        ...policy,
                        verification: {
                          ...policy.verification,
                          blocked_severities: event.target.checked
                            ? [...policy.verification.blocked_severities, severity]
                            : policy.verification.blocked_severities.filter((item) => item !== severity)
                        }
                      })
                    }
                  />
                ))}
              </div>
            </fieldset>
            <TextField
              field="prohibited_packages"
              label={t("environment_policy.fields.prohibited_packages")}
              onChange={(value) =>
                setPolicy({
                  ...policy,
                  verification: {
                    ...policy.verification,
                    prohibited_packages: value
                      .split(/[,\n]/)
                      .map((item) => item.trim())
                      .filter(Boolean)
                  }
                })
              }
              value={policy.verification.prohibited_packages.join(", ")}
            />
          </Card>
          <div className="grid gap-6 lg:grid-cols-2">
            <Card heading={t("environment_policy.base_heading")} help={t("environment_policy.base_help")}>
              <Fields>
                {Object.entries(policy.base).map(([key, value]) => (
                  <NumberField
                    key={key}
                    field={key}
                    label={t(`environment_policy.fields.${key}`)}
                    onChange={(next) => number("base", key, next)}
                    value={value}
                  />
                ))}
              </Fields>
            </Card>
            <Card heading={t("environment_policy.cache_heading")} help={t("environment_policy.cache_help")}>
              <Fields>
                {Object.entries(policy.cache)
                  .filter(([key]) => key !== "prefetch_active")
                  .map(([key, value]) => (
                    <NumberField
                      key={key}
                      field={key}
                      label={t(`environment_policy.fields.${key}`)}
                      onChange={(next) => number("cache", key, next)}
                      value={value as number}
                    />
                  ))}
              </Fields>
              <Checkbox
                data-setting="policy-prefetch_active"
                checked={policy.cache.prefetch_active}
                label={t("environment_policy.fields.prefetch_active")}
                onChange={(event) => setPolicy({ ...policy, cache: { ...policy.cache, prefetch_active: event.target.checked } })}
              />
            </Card>
            <Card heading={t("environment_policy.revocation_heading")} help={t("environment_policy.revocation_help")}>
              <SelectField
                field="severe_running_turns"
                label={t("environment_policy.fields.severe_running_turns")}
                onChange={(value) => setPolicy({ ...policy, revocation: { severe_running_turns: value as Policy["revocation"]["severe_running_turns"] } })}
                options={[
                  ["terminate", t("environment_policy.terminate")],
                  ["allow_to_finish", t("environment_policy.allow_to_finish")]
                ]}
                value={policy.revocation.severe_running_turns}
              />
            </Card>
            <Card heading={t("environment_policy.scratch_heading")} help={t("environment_policy.scratch_help")}>
              <SelectField
                field="scratch_profile"
                label={t("environment_policy.fields.scratch_profile")}
                onChange={(value) => setPolicy({ ...policy, scratch: { ...policy.scratch, profile: value as Policy["scratch"]["profile"] } })}
                options={[
                  ["standard", t("environment_policy.standard_scratch")],
                  ["executable_scratch", t("environment_policy.executable_scratch")]
                ]}
                value={policy.scratch.profile}
              />
              <TextField
                field="scratch_size"
                label={t("environment_policy.fields.scratch_size")}
                onChange={(value) => setPolicy({ ...policy, scratch: { ...policy.scratch, size: value } })}
                value={policy.scratch.size}
              />
            </Card>
          </div>
          <Card heading={t("environment_policy.retention_heading")} help={t("environment_policy.retention_help")}>
            <Link className="text-sm font-medium text-brand hover:underline" to="/admin/retention_settings">
              {t("environment_policy.retention_link")}
            </Link>
          </Card>
          <div>
            <Button disabled={save.isPending} type="submit">
              {save.isPending ? t("environment_policy.saving") : t("environment_policy.save")}
            </Button>
            {save.isError ? (
              <p className="mt-2 text-sm text-danger" role="alert">
                {errorMessage(save.error, t("environment_policy.error_update"))}
              </p>
            ) : null}
          </div>
        </form>
      ) : null}
    </main>
  )
}

function Card({ heading, help, children }: { heading: string; help: string; children: ReactNode }) {
  return (
    <section className="space-y-4 rounded border border-border bg-surface p-4">
      <div>
        <SectionHeading>{heading}</SectionHeading>
        <p className="mt-1 text-sm text-text-secondary">{help}</p>
      </div>
      {children}
    </section>
  )
}
function Fields({ children }: { children: ReactNode }) {
  return <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">{children}</div>
}
function NumberField({
  field,
  label,
  value,
  onChange,
  step = "1"
}: {
  field: string
  label: string
  value: number
  onChange: (value: string) => void
  step?: string
}) {
  return (
    <label data-setting={`policy-${field}`} className="text-sm text-text-primary">
      {label}
      <Input className="mt-1" min={0} onChange={(event) => onChange(event.target.value)} required step={step} type="number" value={value} />
    </label>
  )
}
function TextField({ field, label, value, onChange }: { field: string; label: string; value: string; onChange: (value: string) => void }) {
  return (
    <label data-setting={`policy-${field}`} className="block text-sm text-text-primary">
      {label}
      <Input className="mt-1" onChange={(event) => onChange(event.target.value)} value={value} />
    </label>
  )
}
function SelectField({
  field,
  label,
  value,
  options,
  onChange
}: {
  field: string
  label: string
  value: string
  options: string[][]
  onChange: (value: string) => void
}) {
  return (
    <label data-setting={`policy-${field}`} className="block text-sm text-text-primary">
      {label}
      <Select className="mt-1" onChange={(event) => onChange(event.target.value)} value={value}>
        {options.map(([key, text]) => (
          <option key={key} value={key}>
            {text}
          </option>
        ))}
      </Select>
    </label>
  )
}
