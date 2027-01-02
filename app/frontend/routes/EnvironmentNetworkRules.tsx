import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useAdminSetting } from "../components/ui"
import { useEffect, useState, type FormEvent, type ReactNode } from "react"
import { Link } from "react-router-dom"
import {
  createBuildNetworkRule,
  deleteBuildNetworkRule,
  fetchBuildNetworkRules,
  updateBuildNetworkRule,
  type BuildNetworkRule,
  type BuildNetworkRuleInput,
  type BuildNetworkRulesPayload,
  type BuildNetworkSourceClass
} from "../api/runtimeImageBuildNetworkRules"
import { Button } from "../components/Button"
import { Checkbox } from "../components/Checkbox"
import { Input } from "../components/Input"
import { Select } from "../components/Select"
import { PageHeading, SectionHeading } from "../components/Heading"
import { useConfirm } from "../hooks/useConfirm"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"

const queryKey = ["admin", "runtime_image_build_network_rules"] as const

const emptyRule = (sourceClass = "source_host"): BuildNetworkRuleInput => ({
  source_class: sourceClass,
  host: "",
  port: 443,
  path_prefix: "",
  ecosystem: "",
  required: false,
  enabled: true,
  note: ""
})

function changeSource(current: BuildNetworkRuleInput, source: string) {
  return current.source_class === source ? current : { ...emptyRule(source), enabled: current.enabled }
}

export function EnvironmentNetworkRules() {
  const { t } = useT("admin")
  const query = useQuery({ queryKey, queryFn: fetchBuildNetworkRules })

  return (
    <main aria-label={t("aria_environment_network_rules")} className="mx-auto max-w-6xl space-y-6 p-6">
      <header data-setting="network-rules" className="border-b border-border pb-4">
        <Link className="text-sm font-medium text-brand hover:underline" to="/admin/environment_policy">
          {t("environment_network_rules.back")}
        </Link>
        <PageHeading className="mt-2">{t("environment_network_rules.heading")}</PageHeading>
        <p className="mt-1 text-sm text-text-secondary">{t("environment_network_rules.description")}</p>
      </header>
      {query.isPending ? <p>{t("environment_network_rules.loading")}</p> : null}
      {query.isError ? (
        <p className="text-danger" role="alert">
          {errorMessage(query.error, t("environment_network_rules.error_load"))}
        </p>
      ) : null}
      {query.data ? <RulesView payload={query.data} /> : null}
    </main>
  )
}

function RulesView({ payload }: { payload: BuildNetworkRulesPayload }) {
  const { t } = useT("admin")
  const target = useAdminSetting()
  const [editing, setEditing] = useState<number | null>(null)
  useEffect(() => {
    if (!target) return
    const id = /^network-(\d+)-/.exec(target.id)?.[1]
    if (id) setEditing(Number(id))
  }, [target])
  return (
    <>
      <section className="rounded border border-border bg-surface p-4">
        <SectionHeading>{t("environment_network_rules.add_heading")}</SectionHeading>
        <RuleForm catalogue={payload} initial={emptyRule(payload.source_classes[0]?.key)} onSaved={() => undefined} />
      </section>
      <section className="space-y-3">
        <SectionHeading>{t("environment_network_rules.rules_heading")}</SectionHeading>
        {payload.rules.length === 0 ? (
          <p className="rounded border border-border bg-surface p-4 text-sm text-text-secondary">{t("environment_network_rules.empty")}</p>
        ) : null}
        {payload.rules.map((rule) =>
          editing === rule.id ? (
            <section className="rounded border border-border bg-surface p-4" key={rule.id}>
              <RuleForm catalogue={payload} initial={rule} onCancel={() => setEditing(null)} onSaved={() => setEditing(null)} ruleId={rule.id} />
            </section>
          ) : (
            <RuleRow key={rule.id} onEdit={() => setEditing(rule.id)} rule={rule} />
          )
        )}
      </section>
    </>
  )
}

function RuleRow({ rule, onEdit }: { rule: BuildNetworkRule; onEdit: () => void }) {
  const { t } = useT("admin")
  const client = useQueryClient()
  const { confirm, dialog } = useConfirm()
  const remove = useMutation({
    mutationFn: () => deleteBuildNetworkRule(rule.id),
    onSuccess: () => {
      void client.invalidateQueries({ queryKey: ["admin", "plugin_pages"] })
      return client.invalidateQueries({ queryKey })
    }
  })
  return (
    <article className="rounded border border-border bg-surface p-4">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <p className="font-medium text-text-primary">
            {rule.host}:{rule.port}
          </p>
          <p className="text-sm text-text-secondary">
            {t(`environment_network_rules.source_classes.${rule.source_class}`)}
            {rule.path_prefix || ""}
            {rule.ecosystem ? ` · ${rule.ecosystem}` : ""}
          </p>
        </div>
        <div className="flex gap-2">
          <Button onClick={onEdit} size="sm" variant="secondary">
            {t("environment_network_rules.edit")}
          </Button>
          <Button
            disabled={remove.isPending}
            onClick={async () => {
              if (await confirm({ message: t("environment_network_rules.delete_confirm"), destructive: true })) remove.mutate()
            }}
            size="sm"
            variant="danger"
          >
            {t("environment_network_rules.delete")}
          </Button>
        </div>
      </div>
      <p className="mt-2 text-xs text-text-secondary">
        {rule.enabled ? t("environment_network_rules.enabled") : t("environment_network_rules.disabled")}
        {rule.required ? ` · ${t("environment_network_rules.required_mirror")}` : ""}
        {rule.note ? ` · ${rule.note}` : ""}
      </p>
      {remove.isError ? (
        <p className="mt-2 text-sm text-danger" role="alert">
          {errorMessage(remove.error, t("environment_network_rules.error_delete"))}
        </p>
      ) : null}
      {dialog}
    </article>
  )
}

function RuleForm({
  catalogue,
  initial,
  ruleId,
  onSaved,
  onCancel
}: {
  catalogue: BuildNetworkRulesPayload
  initial: BuildNetworkRuleInput
  ruleId?: number
  onSaved: () => void
  onCancel?: () => void
}) {
  const { t } = useT("admin")
  const client = useQueryClient()
  const [rule, setRule] = useState<BuildNetworkRuleInput>({ ...initial })
  const target = useAdminSetting()
  useEffect(() => {
    if (!target || ruleId) return
    const selected = catalogue.source_classes.find(({ key }) => target.id.startsWith(`network-new-${key}-`))
    if (selected) setRule((current) => changeSource(current, selected.key))
  }, [target, catalogue.source_classes, ruleId])
  const prefix = `network-${ruleId ?? `new-${rule.source_class}`}-`
  const source = catalogue.source_classes.find((item) => item.key === rule.source_class)
  const save = useMutation({
    mutationFn: () => (ruleId ? updateBuildNetworkRule(ruleId, rule) : createBuildNetworkRule(rule)),
    onSuccess: async () => {
      await client.invalidateQueries({ queryKey })
      void client.invalidateQueries({ queryKey: ["admin", "plugin_pages"] })
      if (!ruleId) setRule(emptyRule(catalogue.source_classes[0]?.key))
      onSaved()
    }
  })
  const submit = (event: FormEvent) => {
    event.preventDefault()
    save.mutate()
  }
  return (
    <form className="mt-4 space-y-4" onSubmit={submit}>
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <Field target={prefix + "source_class"} label={t("environment_network_rules.source_class")}>
          <Select onChange={(event) => setRule(changeSource(rule, event.target.value))} value={rule.source_class}>
            {catalogue.source_classes.map((item) => (
              <option key={item.key} value={item.key}>
                {t(`environment_network_rules.source_classes.${item.key}`)}
              </option>
            ))}
          </Select>
        </Field>
        <Field target={prefix + "host"} label={t("environment_network_rules.host")}>
          <Input onChange={(event) => setRule({ ...rule, host: event.target.value })} required value={rule.host} />
        </Field>
        <Field target={prefix + "port"} label={t("environment_network_rules.port")}>
          <Input max={65535} min={1} onChange={(event) => setRule({ ...rule, port: Number(event.target.value) })} required type="number" value={rule.port} />
        </Field>
        {source?.path_scoped ? (
          <Field target={prefix + "path_prefix"} label={t("environment_network_rules.path_prefix")}>
            <Input onChange={(event) => setRule({ ...rule, path_prefix: event.target.value })} placeholder="/organization/" required value={rule.path_prefix} />
          </Field>
        ) : null}
        {source?.ecosystem_configurable ? (
          <EcosystemField prefix={prefix} onChange={(ecosystem) => setRule({ ...rule, ecosystem })} source={source} value={rule.ecosystem} />
        ) : null}
        <Field target={prefix + "note"} label={t("environment_network_rules.note")}>
          <Input onChange={(event) => setRule({ ...rule, note: event.target.value })} value={rule.note || ""} />
        </Field>
      </div>
      <div className="flex flex-wrap gap-4">
        <Checkbox
          data-setting={prefix + "enabled"}
          checked={rule.enabled}
          label={t("environment_network_rules.enabled")}
          onChange={(event) => setRule({ ...rule, enabled: event.target.checked })}
        />
        {source?.requirable ? (
          <Checkbox
            data-setting={prefix + "required_mirror"}
            checked={rule.required}
            label={t("environment_network_rules.required_mirror")}
            onChange={(event) => setRule({ ...rule, required: event.target.checked })}
          />
        ) : null}
      </div>
      <div className="flex gap-2">
        <Button disabled={save.isPending} size="sm" type="submit">
          {save.isPending ? t("environment_network_rules.saving") : t(ruleId ? "environment_network_rules.save" : "environment_network_rules.add")}
        </Button>
        {onCancel ? (
          <Button onClick={onCancel} size="sm" type="button" variant="secondary">
            {t("environment_network_rules.cancel")}
          </Button>
        ) : null}
      </div>
      {save.isError ? (
        <p className="text-sm text-danger" role="alert">
          {errorMessage(save.error, t("environment_network_rules.error_save"))}
        </p>
      ) : null}
    </form>
  )
}

function EcosystemField({
  prefix,
  source,
  value,
  onChange
}: {
  prefix: string
  source: BuildNetworkSourceClass
  value: string
  onChange: (value: string) => void
}) {
  const { t } = useT("admin")
  const options = source.ecosystem_options
  return (
    <Field target={prefix + "ecosystem"} label={t("environment_network_rules.ecosystem")}>
      {options ? (
        <Select onChange={(event) => onChange(event.target.value)} required={source.ecosystem_required} value={value}>
          <option value="">{t("environment_network_rules.choose_ecosystem")}</option>
          {options.map((ecosystem) => (
            <option key={ecosystem} value={ecosystem}>
              {ecosystem}
            </option>
          ))}
        </Select>
      ) : (
        <Input maxLength={32} onChange={(event) => onChange(event.target.value)} required={source.ecosystem_required} value={value} />
      )}
    </Field>
  )
}

function Field({ target, label, children }: { target: string; label: string; children: ReactNode }) {
  return (
    <label data-setting={target} className="text-sm text-text-primary">
      {label}
      <span className="mt-1 block">{children}</span>
    </label>
  )
}
