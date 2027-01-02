import { useMutation, useQueryClient } from "@tanstack/react-query"
import { type MouseEvent, type ReactNode, useState } from "react"
import { patchPluginConfig, type AdminPlugin, type AdminPluginConfigChange, type AdminPluginCredentialOption } from "../api/adminPlugins"
import { ApiError } from "../api/client"
import { Button } from "../components/Button"
import { Checkbox, Input, Select } from "../components/ui"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"

type SchemaEntry = Record<string, unknown>
type Draft = Record<string, unknown>

const entryKey = (entry: SchemaEntry) => String(entry["key"])
const entryType = (entry: SchemaEntry) => String(entry["type"] || "string")
const isEditable = (entry: SchemaEntry) => entryType(entry) !== "secret_env"

function optionFor(options: AdminPluginCredentialOption[], value: unknown) {
  if (value === null || typeof value === "undefined" || value === "") return undefined
  return options.find((option) => String(option.id) === String(value) || option.name === String(value))
}

function formatPlain(value: unknown, empty: string) {
  if (value === null || typeof value === "undefined" || value === "") return empty
  if (typeof value === "object") return JSON.stringify(value)
  return String(value)
}

function issuesFrom(error: unknown): Record<string, string> {
  if (!(error instanceof ApiError) || !error.issues || typeof error.issues !== "object") return {}
  return Object.fromEntries(Object.entries(error.issues as Record<string, unknown>).map(([key, message]) => [key, String(message)]))
}

export function PluginConfigSection({ plugin }: { plugin: AdminPlugin }) {
  const { t } = useT("admin")
  const queryClient = useQueryClient()
  const schema = plugin.config_schema || []
  const [editing, setEditing] = useState(false)
  const [draft, setDraft] = useState<Draft>({})
  const [errors, setErrors] = useState<Record<string, string>>({})
  const credentialOptions = plugin.credential_options || {}

  const save = useMutation({
    mutationFn: (config: Draft) => patchPluginConfig(plugin.name, config),
    onSuccess: () => {
      setEditing(false)
      setErrors({})
      void queryClient.invalidateQueries({ queryKey: ["admin", "plugins"] })
    },
    onError: (error) => setErrors(issuesFrom(error))
  })

  if (schema.length === 0) return <p className="text-sm text-text-secondary">{t("plugins.no_config")}</p>

  const startEditing = (event: MouseEvent<HTMLButtonElement>) => {
    // The browser finishes activating Edit after React renders Save.
    event.preventDefault()
    const initial: Draft = {}
    for (const entry of schema.filter(isEditable)) {
      const value = plugin.config?.[entryKey(entry)]
      initial[entryKey(entry)] = entryType(entry) === "boolean" ? value === true : value === null || typeof value === "undefined" ? "" : value
    }
    setDraft(initial)
    setErrors({})
    save.reset()
    setEditing(true)
  }
  const cancel = () => {
    setEditing(false)
    setErrors({})
    save.reset()
  }
  const submit = () => save.mutate(draft)
  const hasEditable = schema.some(isEditable)
  const generalError = save.isError && Object.keys(errors).length === 0 ? errorMessage(save.error, t("plugins.config_save_error")) : null

  return (
    <form
      className="space-y-4"
      onSubmit={(event) => {
        event.preventDefault()
        if (editing) submit()
      }}
    >
      <div className="space-y-4">
        {schema.map((entry) => {
          const key = entryKey(entry)
          return (
            <ConfigField
              pluginName={plugin.enabled ? plugin.name : undefined}
              draftValue={draft[key]}
              editing={editing && isEditable(entry)}
              entry={entry}
              error={errors[key]}
              key={key}
              onChange={(value) => setDraft((current) => ({ ...current, [key]: value }))}
              options={credentialOptions[key] || []}
              value={plugin.config?.[key]}
            />
          )
        })}
      </div>
      {generalError ? (
        <p className="text-sm text-danger" role="alert">
          {generalError}
        </p>
      ) : null}
      {hasEditable ? (
        <div className="flex gap-2">
          {editing ? (
            <>
              <Button key="save" disabled={save.isPending} type="submit">
                {save.isPending ? t("plugins.config_saving") : t("plugins.config_save")}
              </Button>
              <Button disabled={save.isPending} onClick={cancel} type="button" variant="secondary">
                {t("plugins.config_cancel")}
              </Button>
            </>
          ) : (
            <Button key="edit" onClick={startEditing} type="button" variant="secondary">
              {t("plugins.config_edit")}
            </Button>
          )}
        </div>
      ) : null}
    </form>
  )
}

function ConfigField({
  pluginName,
  entry,
  value,
  draftValue,
  editing,
  error,
  options,
  onChange
}: {
  pluginName?: string
  entry: SchemaEntry
  value: unknown
  draftValue: unknown
  editing: boolean
  error?: string
  options: AdminPluginCredentialOption[]
  onChange: (value: unknown) => void
}) {
  const { t } = useT("admin")
  const key = entryKey(entry)
  const type = entryType(entry)
  const label = String(entry["label"] || key)
  const description = entry["description"] ? String(entry["description"]) : null
  const inputId = `plugin-config-${key}`
  const unset = t("plugins.config_unset")

  let control: ReactNode
  if (type === "secret_env") {
    const present = typeof value === "object" && value !== null && (value as Record<string, unknown>)["present"] === true
    control = (
      <span>
        {present ? t("plugins.config_secret_set") : t("plugins.config_secret_not_set")}
        {entry["env_var"] ? <span className="text-text-secondary"> · {t("plugins.config_secret_env", { name: String(entry["env_var"]) })}</span> : null}
      </span>
    )
  } else if (!editing) {
    control = <ReadValue entry={entry} options={options} unset={unset} value={value} />
  } else if (type === "boolean") {
    control = <Checkbox checked={draftValue === true} id={inputId} invalid={!!error} label={label} onChange={(event) => onChange(event.target.checked)} />
  } else if (type === "credential") {
    const current = draftValue === null || typeof draftValue === "undefined" ? "" : String(draftValue)
    const match = optionFor(options, current)
    control = (
      <Select id={inputId} invalid={!!error} onChange={(event) => onChange(event.target.value)} value={current}>
        <option value="">{t("plugins.config_credential_none")}</option>
        {current && !match ? <option value={current}>{t("plugins.config_credential_missing", { value: current })}</option> : null}
        {options.map((option) => (
          <option key={option.id} value={match === option ? current : option.name}>
            {option.name}
            {option.credential_type ? ` (${option.credential_type})` : ""}
          </option>
        ))}
      </Select>
    )
  } else {
    control = (
      <Input
        id={inputId}
        invalid={!!error}
        onChange={(event) => onChange(event.target.value)}
        type={type === "integer" ? "number" : "text"}
        value={draftValue === null || typeof draftValue === "undefined" ? "" : String(draftValue)}
      />
    )
  }

  return (
    <div data-setting={pluginName && isEditable(entry) ? `plugin-setting-${pluginName}-${key}` : undefined} className="grid gap-1 text-sm">
      {editing && type === "boolean" ? null : (
        <label className="font-medium text-text-secondary" htmlFor={editing ? inputId : undefined}>
          {label}
        </label>
      )}
      <div className="break-words text-text-primary">{control}</div>
      {description ? <p className="text-xs text-text-secondary">{description}</p> : null}
      {error ? (
        <p className="text-xs text-danger" role="alert">
          {error}
        </p>
      ) : null}
    </div>
  )
}

function ReadValue({ entry, value, options, unset }: { entry: SchemaEntry; value: unknown; options: AdminPluginCredentialOption[]; unset: string }) {
  const { t } = useT("admin")
  const type = entryType(entry)
  if (type === "boolean") return <>{value === true ? t("plugins.config_yes") : value === false ? t("plugins.config_no") : unset}</>
  if (type === "credential" && value !== null && typeof value !== "undefined" && value !== "") {
    if (optionFor(options, value)) return <>{String(value)}</>
    return <span title={t("plugins.config_credential_missing_hint")}>{t("plugins.config_credential_missing", { value: String(value) })}</span>
  }
  return <>{formatPlain(value, "-")}</>
}

export function PluginConfigHistory({ history }: { history: AdminPluginConfigChange[] }) {
  const { t } = useT("admin")
  if (history.length === 0) return <p className="text-sm text-text-secondary">{t("plugins.config_history_empty")}</p>

  return (
    <ul className="space-y-2 text-sm">
      {history.map((change) => (
        <li className="min-w-0 rounded-md border border-border p-2" key={change.id}>
          <p className="text-text-secondary">
            {new Date(change.occurred_at).toLocaleString()} ·{" "}
            {t("plugins.config_history_by", {
              actor: change.actor || t("plugins.config_history_unknown_actor"),
              source: t(change.source === "api" ? "plugins.config_source_api" : "plugins.config_source_ui")
            })}
          </p>
          <ul className="mt-1 space-y-0.5">
            {change.changed_keys.map((key) => (
              <li className="break-words" key={key}>
                <span className="font-medium">{key}</span>: {formatPlain(change.old_values[key], "-")} → {formatPlain(change.new_values[key], "-")}
              </li>
            ))}
          </ul>
        </li>
      ))}
    </ul>
  )
}
