import type { AdminSearchMetadata } from "../../api/adminPluginPages"
import type { SettingsPage } from "../../components/settingsSearch/search"

type Translate = (key: string, options?: { table?: string; defaultValue?: string }) => string
type Fields = NonNullable<SettingsPage["fields"]>

export function retentionFields(t: Translate, tables: AdminSearchMetadata["tables"]): Fields {
  const fields: Fields = [
    { id: "retention-available-space-override", label: t("retention_settings.available_space_override_label") },
    { id: "retention-rollback", label: t("retention_settings.rollback_count_label") },
    { id: "retention-launch-failure", label: t("retention_settings.launch_failure_threshold_label") }
  ]
  for (const { key, table_name: table, archivable } of tables) {
    fields.push(
      { id: `retention-value-${key}`, label: t("retention_settings.retention_value_label", { table }) },
      { id: `retention-infinite-${key}`, label: `${t("retention_settings.infinite_label")} · ${table}` }
    )
    if (archivable) fields.push({ id: `retention-archive-${key}`, label: `${t("retention_settings.archives.archive_before_delete_label")} · ${table}` })
  }
  return fields
}

export function adminSearchFields(t: Translate, data?: AdminSearchMetadata): Record<string, Fields> {
  const fields: Record<string, Fields> = {
    retention_settings: retentionFields(t, data?.tables ?? []),
    console: ["polling", "runs", "permissions"].map((key) => ({
      id: `console-${key}`,
      label: t(`console.${key}_title`),
      aliases: (key === "permissions" ? ["enable", "disable"] : ["pause", "resume"]).map((action) => t(`console.${key}_${action}`))
    })),
    work_units: [
      { id: "work-unit-debug", label: t("work_units.show_user_debug"), aliases: [t("work_units.hide_user_debug"), t("settings.show_work_unit_debug_label")] }
    ],
    invitations: [{ id: "invitation-email", label: t("invitations.email_label") }],
    users: [],
    teams: [{ id: "team-create", label: `${t("teams.create_team")} · ${t("teams.name_label")}` }],
    plugins: ["name", "url"].map((key) => ({ id: `registry-${key}`, label: t(`plugins.registries.${key}`) })),
    environment_policy: [],
    features: []
  }
  if (!data) return fields
  for (const id of data.users) {
    const to = `/admin/users/${id}`
    for (const key of ["aria_role", "scheduling"]) fields.users.push({ id: `user-${key}-${id}`, label: `${t(`users.${key}`)} · #${id}`, to })
  }
  for (const { id, members, per_page } of data.teams) {
    const to = `/admin/teams/${id}`
    for (const key of ["name", "email", "role"]) fields.teams.push({ id: `team-${key}-${id}`, label: `${t(`teams.${key}_label`)} · #${id}`, to })
    members.forEach((member, index) =>
      fields.teams.push({
        id: `membership-${member}`,
        label: `${t("teams.role_label")} · #${id} · ${t("teams.members")} #${member}`,
        to: `${to}?membership_page=${Math.floor(index / per_page) + 1}`
      })
    )
  }
  for (const feature of data.features) {
    const label = t(feature.name_i18n_key ?? `features.slugs.${feature.slug}.name`, { defaultValue: feature.name })
    fields.features.push({ id: `feature-${feature.slug}`, label, aliases: [feature.slug, ...(feature.experimental ? [t("features.enable_beta_mode")] : [])] })
  }
  for (const id of data.registries) fields.plugins.push({ id: `registry-${id}`, label: `${t("plugins.registries.heading")} · #${id}` })
  for (const plugin of data.plugins) {
    const name = plugin.label_key ? t(plugin.label_key, { defaultValue: plugin.label }) : plugin.label
    const to = `/admin/plugins/${encodeURIComponent(plugin.name)}`
    if (plugin.toggle)
      fields.plugins.push({
        id: `plugin-toggle-${plugin.name}`,
        label: `${name} · ${t("plugins.enable")} / ${t("plugins.disable")}`,
        to,
        aliases: [plugin.name, ...(plugin.experimental ? [t("features.enable_beta_mode")] : [])]
      })
    for (const field of plugin.fields) {
      const label = field.label
      fields.plugins.push({ id: `plugin-setting-${plugin.name}-${field.key}`, label: `${label} · ${name}`, to, aliases: [field.key] })
    }
  }
  for (const key of data.policy) {
    const label = t(`environment_policy.fields.${key}`)
    fields.environment_policy.push({ id: `policy-${key}`, label: key.startsWith("scratch_") ? `${t("environment_policy.scratch_heading")} · ${label}` : label })
  }
  for (const severity of data.severities)
    fields.environment_policy.push({
      id: `policy-severity-${severity}`,
      label: `${t("environment_policy.fields.blocked_severities")} · ${t(`environment_policy.severities.${severity}`)}`
    })
  const to = "/admin/environment_policy/network_rules"
  fields.environment_policy.push({ id: "network-rules", label: t("environment_network_rules.heading"), to })
  for (const [id, kind] of [...data.sources.map(({ key }) => [`new-${key}`, key] as const), ...data.rules]) {
    const source = data.sources.find((item) => item.key === kind)
    if (!source) continue
    const context = typeof id === "number" ? `#${id}` : t("environment_network_rules.add_heading")
    const keys = ["source_class", "host", "port", "note", "enabled"]
    if (source.path_scoped) keys.push("path_prefix")
    if (source.ecosystem_configurable) keys.push("ecosystem")
    if (source.requirable) keys.push("required_mirror")
    for (const key of keys)
      fields.environment_policy.push({
        id: `network-${id}-${key}`,
        to,
        label: `${t(`environment_network_rules.${key}`)} · ${t(`environment_network_rules.source_classes.${kind}`)} · ${context}`
      })
  }
  return fields
}
