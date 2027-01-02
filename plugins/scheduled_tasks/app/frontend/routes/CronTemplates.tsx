import { withActionSource } from "../api/actionSource"
import { useActionPublisher } from "@app/pluginSdk"
import { PageHeading } from "@app/components/Heading"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { FormEvent, ReactNode } from "react"
import { useEffect, useState } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import {
  createCronTemplate,
  deleteCronTemplate,
  fetchCronTemplate,
  fetchCronTemplates,
  previewCronTemplateSchedule,
  updateCronTemplate,
  type CronTemplateDetail,
  type CronTemplateInput,
  type CronTemplateRow
} from "@app/api/cronTemplates"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { errorMessage } from "@app/lib/errorMessage"
import { useConfirm } from "@app/hooks/useConfirm"
import { AdminEventLogTable, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import { Button, DataTable, DescriptionList, Form, Page, buttonClasses } from "@app/components/ui"
import { Input } from "@app/components/Input"
import { fetchRepositorySkills, type SkillSummary } from "@app/api/skills"
import { initialArgs, SkillOption, SkillParameterInput } from "@app/routes/RepositorySkillNew"
import { useTimeZones } from "@app/contexts/TimeZoneContext"
import { fetchScheduledTaskRepositoryOptions } from "../api/scheduledTasks"

const defaultPolicies = ["skip", "pile", "replace"]
const emptyTemplate: CronTemplateInput = {
  name: "",
  description: "",
  cron_expression: "0 9 * * 1",
  schedule_input: "Every Monday at 9:00 AM",
  schedule_expression: "",
  schedule_timezone: "UTC",
  pr_pileup_policy: "skip",
  prompt: "",
  skill_name: "",
  skill_args: {},
  enabled: true
}
export function CronTemplatesIndex() {
  const { t } = useT("settings")
  usePageTitle(t("cron_templates.heading"))
  const location = useLocation()
  const basePath = routeBase(location.pathname)
  const templates = useQuery({
    queryKey: ["cron_templates"],
    queryFn: fetchCronTemplates
  })

  return (
    <Page.Root aria-label={t("aria_cron_templates")} gutter="responsive">
      <Page.Header className="flex-col gap-3 sm:flex-row">
        <div>
          <PageHeading>{t("cron_templates.heading")}</PageHeading>
          <p className="mt-1 max-w-2xl text-sm text-gray-600 dark:text-gray-400">{t("cron_templates.description")}</p>
        </div>
        <Link className={buttonClasses("primary", "md", "self-start")} to={`${basePath}/new`}>
          {t("cron_templates.new")}
        </Link>
      </Page.Header>

      {templates.isPending ? <PanelMessage>{t("cron_templates.loading")}</PanelMessage> : null}
      {templates.isError ? <CronTemplatesError error={templates.error} /> : null}
      {templates.isSuccess ? <TemplatesTable basePath={basePath} templates={templates.data.templates} /> : null}
    </Page.Root>
  )
}

export function CronTemplateDetailRoute() {
  const { t } = useT("settings")
  const location = useLocation()
  const params = useParams()
  const id = params.id || ""
  const basePath = routeBase(location.pathname)
  const prefix = routePrefix(location.pathname)
  const detail = useQuery({
    queryKey: ["cron_templates", id],
    queryFn: () => fetchCronTemplate(id),
    enabled: id.length > 0
  })

  return (
    <Page.Root aria-label={t("aria_cron_template_detail")} gutter="responsive">
      {detail.isPending ? <PanelMessage>{t("cron_templates.loading_template")}</PanelMessage> : null}
      {detail.isError ? <CronTemplatesError error={detail.error} /> : null}
      {detail.isSuccess ? <TemplateDetail basePath={basePath} payload={detail.data} prefix={prefix} /> : null}
    </Page.Root>
  )
}

export function CronTemplateFormRoute({ mode }: { mode: "new" | "edit" }) {
  const { t } = useT("settings")
  const { server: serverTimeZone } = useTimeZones()
  const location = useLocation()
  const params = useParams()
  const id = params.id || ""
  const basePath = routeBase(location.pathname)
  const index = useQuery({
    queryKey: ["cron_templates"],
    queryFn: fetchCronTemplates
  })
  const detail = useQuery({
    queryKey: ["cron_templates", id],
    queryFn: () => fetchCronTemplate(id),
    enabled: mode === "edit" && id.length > 0
  })
  const repositoryOptions = useQuery({
    queryKey: ["scheduled_tasks", "new_repository_options"],
    queryFn: fetchScheduledTaskRepositoryOptions,
    enabled: mode === "new"
  })

  const loading = index.isPending || (mode === "edit" && detail.isPending) || (mode === "new" && repositoryOptions.isPending)
  const error = index.error || detail.error || repositoryOptions.error
  const policies = index.data?.pr_pileup_policies || detail.data?.pr_pileup_policies || defaultPolicies
  const repositories = mode === "new" ? repositoryOptions.data?.repositories || [] : detail.data?.repositories || []
  const { t: labels } = useT("scheduled_tasks")
  const revision = new URLSearchParams(location.search).get("revision")
  const stale = mode === "edit" && revision && detail.data && revision !== detail.data.template.updated_at
  const initial = mode === "edit" && detail.data ? inputFromTemplate(detail.data.template) : { ...emptyTemplate, schedule_timezone: serverTimeZone }

  return (
    <Page.Root aria-label={mode === "new" ? "New cron template" : "Edit cron template"} gutter="responsive" size="form">
      <Page.Header className="block">
        <PageHeading>{mode === "new" ? t("cron_templates.new_heading") : t("cron_templates.edit_heading")}</PageHeading>
        <p className="mt-1 text-sm text-gray-600 dark:text-gray-400">
          {mode === "new" ? t("cron_templates.new_description") : t("cron_templates.edit_description")}
        </p>
      </Page.Header>

      {loading ? <PanelMessage>{t("cron_templates.loading_form")}</PanelMessage> : null}
      {error ? <CronTemplatesError error={error} /> : null}
      {stale ? <PanelMessage tone="error">{labels("actions.stale")}</PanelMessage> : null}
      {!loading && !error && !stale ? (
        <CronTemplateForm
          basePath={basePath}
          id={Number(id)}
          initial={initial}
          key={`${mode}:${id}`}
          mode={mode}
          policies={policies}
          repositories={repositories}
        />
      ) : null}
    </Page.Root>
  )
}

function TemplatesTable({ templates, basePath }: { templates: CronTemplateRow[]; basePath: string }) {
  const { t } = useT("settings")

  if (templates.length === 0) {
    return (
      <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-8 text-center">
        <p className="text-gray-600 dark:text-gray-400">{t("cron_templates.no_templates_heading")}</p>
        <p className="mt-2 text-sm text-gray-500 dark:text-gray-400">{t("cron_templates.no_templates_description")}</p>
        <Link className={buttonClasses("primary", "md", "mt-4")} to={`${basePath}/new`}>
          {t("cron_templates.create_first")}
        </Link>
      </section>
    )
  }

  return (
    <AdminEventLogTable
      columns={templateColumns({ basePath, t })}
      defaultSort={{ column: "name", direction: "asc" }}
      getRowKey={(template) => template.id}
      localSort
      panel={{ summary: t("cron_templates.heading"), meta: t("cron_templates.table_count", { count: templates.length }) }}
      rows={templates}
      storageKey="syrus.cron_templates.columns"
    />
  )
}

function templateColumns({ basePath, t }: { basePath: string; t: ReturnType<typeof useT>["t"] }): Array<AdminEventLogTableColumn<CronTemplateRow>> {
  return [
    {
      key: "name",
      header: t("cron_templates.col_name"),
      className: "font-medium",
      render: (template) => (
        <>
          <Link className="text-brand underline hover:no-underline" to={`${basePath}/${template.id}`}>
            {template.name}
          </Link>
          {template.description ? <p className="mt-0.5 text-xs font-normal text-gray-500 dark:text-gray-400">{template.description}</p> : null}
        </>
      ),
      sort: "name",
      sortValue: (template) => template.name
    },
    {
      key: "schedule",
      header: t("cron_templates.col_schedule"),
      render: (template) => template.schedule_explanation || template.cron_expression,
      sort: "schedule",
      sortValue: (template) => template.schedule_explanation || template.cron_expression
    },
    {
      key: "pileup",
      header: t("cron_templates.col_pileup"),
      render: (template) => template.pr_pileup_policy,
      sort: "pileup",
      sortValue: (template) => template.pr_pileup_policy
    },
    {
      key: "applied",
      header: t("cron_templates.col_applied"),
      className: "text-gray-600 dark:text-gray-400",
      render: (template) => t("cron_templates.repos", { count: template.applied_tasks_count }),
      sort: "applied",
      sortValue: (template) => template.applied_tasks_count
    },
    {
      key: "status",
      header: t("cron_templates.col_status"),
      render: (template) => <StatusPill enabled={template.enabled} />,
      sort: "status",
      sortValue: (template) => Number(template.enabled)
    },
    {
      key: "open",
      header: <span className="sr-only">{t("cron_templates.col_open")}</span>,
      label: t("cron_templates.col_open"),
      align: "right",
      pin: "end",
      render: (template) => (
        <Link className="text-brand underline hover:no-underline" to={`${basePath}/${template.id}`}>
          {t("cron_templates.col_open")}
        </Link>
      ),
      required: true
    }
  ]
}

function TemplateDetail({ payload, basePath, prefix }: { payload: Awaited<ReturnType<typeof fetchCronTemplate>>; basePath: string; prefix: string }) {
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  useActionPublisher({ current: { type: "cron_template", id: String(payload.template.id), revision: payload.template.updated_at } })
  const destroy = useMutation({
    mutationFn: () => deleteCronTemplate(payload.template.id),
    onSuccess: () => {
      queryClient.setQueryData<Awaited<ReturnType<typeof fetchCronTemplates>>>(["cron_templates"], (current) =>
        current ? { ...current, templates: current.templates.filter((template) => template.id !== payload.template.id) } : current
      )
      navigate(basePath)
    }
  })

  return (
    <>
      <Page.Header className="flex-col gap-3 sm:flex-row">
        <div>
          <div className="flex items-center gap-3">
            <PageHeading>{payload.template.name}</PageHeading>
            <StatusPill enabled={payload.template.enabled} />
          </div>
          {payload.template.description ? <p className="mt-1 text-sm text-gray-600 dark:text-gray-400">{payload.template.description}</p> : null}
        </div>
        <div className="flex items-center gap-2">
          <Link
            className="rounded border border-gray-300 dark:border-gray-600 px-3 py-1.5 text-sm hover:bg-gray-50 dark:hover:bg-gray-800"
            to={`${basePath}/${payload.template.id}/edit`}
          >
            {t("cron_templates.edit")}
          </Link>
          <button
            className="rounded border border-gray-300 dark:border-gray-600 px-3 py-1.5 text-sm text-red-700 dark:text-red-300 hover:bg-red-50 dark:hover:bg-red-950/50 disabled:cursor-not-allowed disabled:text-red-300 dark:disabled:text-red-500"
            disabled={destroy.isPending}
            onClick={async () => {
              if (await confirm({ message: t("cron_templates.confirm_delete"), destructive: true })) {
                destroy.mutate()
              }
            }}
            type="button"
          >
            {destroy.isPending ? t("cron_templates.deleting") : t("cron_templates.delete")}
          </button>
        </div>
      </Page.Header>

      {destroy.isError ? <PanelMessage tone="error">{errorMessage(destroy.error, t("cron_templates.error_delete"))}</PanelMessage> : null}

      <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
        <h2 className="mb-2 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("cron_templates.section_schedule")}</h2>
        <DescriptionList.Root>
          <DescriptionList.Item label={t("cron_templates.cron_expression_label")}>
            {payload.template.schedule_explanation || payload.template.cron_expression}
          </DescriptionList.Item>
          <DescriptionList.Item descriptionClassName="font-mono text-xs" label={t("cron_templates.semantics_label")}>
            {payload.template.schedule_expression}
          </DescriptionList.Item>
          <DescriptionList.Item label={t("cron_templates.field_timezone")}>{payload.template.schedule_timezone}</DescriptionList.Item>
          <DescriptionList.Item label={t("cron_templates.pr_pileup_policy_label")}>{payload.template.pr_pileup_policy}</DescriptionList.Item>
        </DescriptionList.Root>
      </section>

      <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
        <h2 className="mb-2 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">
          {t(payload.template.skill_name ? "cron_templates.section_skill" : "cron_templates.section_prompt")}
        </h2>
        <pre className="whitespace-pre-wrap rounded border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 p-3 font-mono text-xs">
          {payload.template.skill_name ? `${payload.template.skill_name}\n${JSON.stringify(payload.template.skill_args, null, 2)}` : payload.template.prompt}
        </pre>
      </section>

      <AppliedTasks prefix={prefix} tasks={payload.applied_tasks} />
      <RepositoryApplyLinks prefix={prefix} repositories={payload.repositories} />
      {dialog}
    </>
  )
}

function CronTemplateForm({
  id,
  mode,
  initial,
  policies,
  repositories,
  basePath
}: {
  id: number
  mode: "new" | "edit"
  initial: CronTemplateInput
  policies: string[]
  repositories: Array<{ id: number; slug: string }>
  basePath: string
}) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const [values, setValues] = useState<CronTemplateInput>(initial)
  const [taskSource, setTaskSource] = useState<"prompt" | "skill">(initial.skill_name ? "skill" : "prompt")
  const [repositoryId, setRepositoryId] = useState(repositories[0]?.id.toString() || "")
  const skills = useQuery({
    queryKey: ["repositories", repositoryId, "skills"],
    queryFn: () => fetchRepositorySkills(repositoryId),
    enabled: taskSource === "skill" && repositoryId.length > 0
  })
  const selectedSkill = skills.data?.skills.find((skill) => skill.name === values.skill_name) || null

  function selectTaskSource(source: "prompt" | "skill") {
    setTaskSource(source)
    setValues((current) => (source === "prompt" ? { ...current, skill_name: "", skill_args: {} } : { ...current, prompt: "" }))
  }

  function selectSkill(skill: SkillSummary) {
    setValues((current) => ({ ...current, prompt: "", skill_name: skill.name, skill_args: initialArgs(skill) }))
  }
  const { search } = useLocation()
  const save = useMutation({
    mutationFn: (structuredIntent: Record<string, unknown> | null) =>
      mode === "new"
        ? createCronTemplate(submitInput(values, structuredIntent, repositoryId))
        : updateCronTemplate(id, withActionSource(submitInput(values, structuredIntent, repositoryId), search)),
    onSuccess: (payload) => {
      queryClient.setQueryData(["cron_templates", String(payload.template.id)], payload)
      void queryClient.invalidateQueries({ queryKey: ["cron_templates"] })
      navigate(`${basePath}/${payload.template.id}`)
    }
  })
  const preview = useMutation({
    mutationFn: previewCronTemplateSchedule
  })
  // See ScheduledTasks.tsx's identical guard: don't show a preview result
  // that no longer matches the currently-typed input.
  const previewMatchesInput = preview.data?.schedule_input === values.schedule_input && preview.data?.schedule_timezone === values.schedule_timezone
  const previewErrors = previewMatchesInput ? preview.data?.errors || [] : []
  const previewExplanation = preview.data ? (previewMatchesInput ? preview.data.schedule_explanation : null) : values.schedule_explanation
  const previewSource = previewMatchesInput ? preview.data?.source : null

  useEffect(() => {
    if (!values.schedule_input.trim()) return

    const timer = window.setTimeout(() => preview.mutate({ scheduleInput: values.schedule_input, scheduleTimezone: values.schedule_timezone }), 300)
    return () => window.clearTimeout(timer)
  }, [values.schedule_input, values.schedule_timezone])

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    save.mutate(previewMatchesInput ? (preview.data?.structured_intent ?? null) : null)
  }

  return (
    <form className="space-y-5" onSubmit={submit}>
      {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("cron_templates.error_save"))}</PanelMessage> : null}
      <Form.Field controlId="cron-template-name">
        <Form.Label>{t("cron_templates.field_name")}</Form.Label>
        <Form.Input onChange={(event) => setValues({ ...values, name: event.target.value })} type="text" value={values.name} />
      </Form.Field>
      <Form.Field controlId="cron-template-description">
        <Form.Label>{t("cron_templates.field_description")}</Form.Label>
        <Form.Input onChange={(event) => setValues({ ...values, description: event.target.value })} type="text" value={values.description} />
      </Form.Field>
      <Form.Field controlId="cron-template-schedule">
        <Form.Label>{t("cron_templates.field_schedule")}</Form.Label>
        <Form.Input
          onChange={(event) => setValues({ ...values, schedule_input: event.target.value, cron_expression: event.target.value })}
          placeholder={t("cron_templates.schedule_placeholder")}
          type="text"
          value={values.schedule_input}
        />
        <SchedulePreviewState errors={previewErrors} explanation={previewExplanation} loading={preview.isPending} source={previewSource} />
        <Form.HelpText>{t("cron_templates.schedule_help")}</Form.HelpText>
      </Form.Field>
      <Form.Field controlId="cron-template-timezone">
        <Form.Label>{t("cron_templates.field_timezone")}</Form.Label>
        <Form.Input onChange={(event) => setValues({ ...values, schedule_timezone: event.target.value })} type="text" value={values.schedule_timezone} />
      </Form.Field>
      <Form.Field controlId="cron-template-pileup">
        <Form.Label>{t("cron_templates.field_pileup")}</Form.Label>
        <Form.Select onChange={(event) => setValues({ ...values, pr_pileup_policy: event.target.value })} value={values.pr_pileup_policy}>
          {policies.map((policy) => (
            <option key={policy} value={policy}>
              {policy}
            </option>
          ))}
        </Form.Select>
      </Form.Field>
      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-text-primary">{t("cron_templates.field_task_source")}</legend>
        <div className="flex gap-4 text-sm text-text-primary">
          <label className="flex w-auto items-center gap-2">
            <Input
              checked={taskSource === "prompt"}
              className="h-4 w-4 accent-brand"
              fullWidth={false}
              name="cron-template-source"
              onChange={() => selectTaskSource("prompt")}
              type="radio"
            />
            {t("cron_templates.task_source_prompt")}
          </label>
          <label className="flex w-auto items-center gap-2">
            <Input
              checked={taskSource === "skill"}
              className="h-4 w-4 accent-brand"
              fullWidth={false}
              name="cron-template-source"
              onChange={() => selectTaskSource("skill")}
              type="radio"
            />
            {t("cron_templates.task_source_skill")}
          </label>
        </div>
      </fieldset>
      {taskSource === "prompt" ? (
        <Form.Field controlId="cron-template-prompt">
          <Form.Label>{t("cron_templates.field_prompt")}</Form.Label>
          <Form.Textarea className="font-mono" onChange={(event) => setValues({ ...values, prompt: event.target.value })} rows={8} value={values.prompt} />
        </Form.Field>
      ) : (
        <>
          <Form.Field controlId="cron-template-repository">
            <Form.Label>{t("cron_templates.field_skill_repository")}</Form.Label>
            <Form.Select onChange={(event) => setRepositoryId(event.target.value)} value={repositoryId}>
              {repositories.map((repository) => (
                <option key={repository.id} value={repository.id}>
                  {repository.slug}
                </option>
              ))}
            </Form.Select>
            <Form.HelpText>{t("cron_templates.skill_repository_help")}</Form.HelpText>
          </Form.Field>
          {skills.data?.skills.map((skill) => (
            <SkillOption key={skill.name} onSelect={() => selectSkill(skill)} selected={skill.name === values.skill_name} skill={skill} />
          ))}
          {selectedSkill?.parameters.map((field) => (
            <SkillParameterInput
              field={field}
              key={field.key}
              onChange={(value) => setValues((current) => ({ ...current, skill_args: { ...current.skill_args, [field.key]: value } }))}
              value={values.skill_args[field.key]}
            />
          ))}
        </>
      )}
      <Form.Field controlId="cron-template-enabled">
        <Form.Checkbox
          checked={values.enabled}
          label={t("cron_templates.field_enabled")}
          onChange={(event) => setValues({ ...values, enabled: event.target.checked })}
        />
      </Form.Field>
      <div className="flex items-center gap-3">
        <Button disabled={save.isPending || (taskSource === "skill" && !values.skill_name)} type="submit" variant="primary">
          {save.isPending ? t("cron_templates.saving") : mode === "new" ? t("cron_templates.create") : t("cron_templates.save")}
        </Button>
        <Link
          className="text-sm text-gray-600 dark:text-gray-400 hover:text-gray-900 dark:hover:text-gray-100"
          to={mode === "new" ? basePath : `${basePath}/${id}`}
        >
          {t("cron_templates.cancel")}
        </Link>
      </div>
    </form>
  )
}

function AppliedTasks({ tasks, prefix }: { tasks: Awaited<ReturnType<typeof fetchCronTemplate>>["applied_tasks"]; prefix: string }) {
  const { t } = useT("settings")
  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <h2 className="mb-3 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("cron_templates.section_applied")}</h2>
      {tasks.length === 0 ? (
        <p className="text-sm text-gray-600 dark:text-gray-400">{t("cron_templates.not_applied")}</p>
      ) : (
        <DataTable.Root density="compact" wrapperClassName="rounded-none border-0">
          <DataTable.Header>
            <DataTable.Row>
              <DataTable.HeadCell>{t("cron_templates.applied_tasks_col_repo")}</DataTable.HeadCell>
              <DataTable.HeadCell>{t("cron_templates.applied_tasks_col_task")}</DataTable.HeadCell>
              <DataTable.HeadCell>{t("cron_templates.applied_tasks_col_state")}</DataTable.HeadCell>
              <DataTable.HeadCell>{t("cron_templates.applied_tasks_col_fired")}</DataTable.HeadCell>
            </DataTable.Row>
          </DataTable.Header>
          <DataTable.Body>
            {tasks.map((task) => (
              <DataTable.Row key={task.id}>
                <DataTable.Cell className="font-mono">
                  <Link className="text-brand underline hover:no-underline" to={withRoutePrefix(task.repository_path, prefix)}>
                    {task.repository_slug}
                  </Link>
                </DataTable.Cell>
                <DataTable.Cell>
                  <Link className="text-brand underline hover:no-underline" to={withRoutePrefix(task.scheduled_task_path, prefix)}>
                    {task.name}
                  </Link>
                </DataTable.Cell>
                <DataTable.Cell>
                  <StatePill state={task.state} />
                </DataTable.Cell>
                <DataTable.Cell className="text-gray-500 dark:text-gray-400">
                  <RelativeTimestamp fallback={t("cron_templates.never")} value={task.last_fired_at} />
                </DataTable.Cell>
              </DataTable.Row>
            ))}
          </DataTable.Body>
        </DataTable.Root>
      )}
    </section>
  )
}

function RepositoryApplyLinks({ repositories, prefix }: { repositories: Awaited<ReturnType<typeof fetchCronTemplate>>["repositories"]; prefix: string }) {
  const { t } = useT("settings")
  if (repositories.length === 0) return null

  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <h2 className="mb-2 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("cron_templates.section_apply")}</h2>
      <div className="flex flex-wrap gap-2">
        {repositories.map((repository) => (
          <Link
            className="inline-block rounded border border-gray-300 px-2.5 py-1 font-mono text-xs hover:border-brand/30 hover:bg-brand/10 hover:text-brand dark:border-gray-600"
            to={withRoutePrefix(repository.new_scheduled_task_path, prefix)}
            key={repository.id}
          >
            {repository.slug}
          </Link>
        ))}
      </div>
    </section>
  )
}

function SchedulePreviewState({
  explanation,
  errors,
  loading,
  source
}: {
  explanation?: string | null
  errors: string[]
  loading: boolean
  source?: string | null
}) {
  const { t } = useT("settings")
  if (loading) return <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("cron_templates.preview_loading")}</p>
  if (errors.length > 0) return <p className="mt-1 text-xs text-red-600 dark:text-red-400">{errors.join(", ")}</p>
  if (explanation) {
    return (
      <p className="mt-1 text-xs text-emerald-700 dark:text-emerald-300">
        {explanation}
        {source === "structured_intent" ? <span className="ml-1 text-emerald-600 dark:text-emerald-400">{t("cron_templates.preview_via_ai")}</span> : null}
      </p>
    )
  }
  return null
}

function StatusPill({ enabled }: { enabled: boolean }) {
  const { t } = useT("settings")
  return enabled ? (
    <span className="inline-block rounded bg-green-100 dark:bg-green-950/40 px-2 py-0.5 text-xs font-medium text-green-700 dark:text-green-300">
      {t("cron_templates.enabled")}
    </span>
  ) : (
    <span className="inline-block rounded bg-gray-100 dark:bg-gray-800 px-2 py-0.5 text-xs font-medium text-gray-500 dark:text-gray-400">
      {t("cron_templates.disabled")}
    </span>
  )
}

function StatePill({ state }: { state: string }) {
  const styles: Record<string, string> = {
    scheduled: "bg-green-100 dark:bg-green-950/40 text-green-700 dark:text-green-300",
    paused: "bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-400",
    auto_paused: "bg-red-100 dark:bg-red-950/40 text-red-700 dark:text-red-300",
    fired: "bg-info/10 text-info"
  }
  return (
    <span
      className={`inline-block rounded px-2 py-0.5 text-xs font-medium ${styles[state] || "bg-gray-100 dark:bg-gray-800 text-gray-700 dark:text-gray-300"}`}
    >
      {state}
    </span>
  )
}

function CronTemplatesError({ error }: { error: Error }) {
  const { t } = useT("settings")
  return <PanelMessage tone="error">{errorMessage(error, t("cron_templates.error_load"))}</PanelMessage>
}

function PanelMessage({ children, tone = "muted" }: { children: ReactNode; tone?: "muted" | "error" }) {
  return <div className={`p-4 text-sm ${tone === "error" ? "text-red-700 dark:text-red-300" : "text-gray-600 dark:text-gray-400"}`}>{children}</div>
}

function routeBase(pathname: string) {
  return `${routePrefix(pathname)}/cron_templates`
}

function submitInput(values: CronTemplateInput, structuredIntent: Record<string, unknown> | null, repositoryId: string): CronTemplateInput {
  return { ...values, structured_intent: structuredIntent, validation_repository_id: values.skill_name ? repositoryId : undefined }
}

function inputFromTemplate(template: CronTemplateDetail): CronTemplateInput {
  return {
    name: template.name,
    description: template.description || "",
    cron_expression: template.cron_expression,
    schedule_input: template.schedule_input || template.cron_expression,
    schedule_expression: template.schedule_expression || "",
    schedule_timezone: template.schedule_timezone || "UTC",
    pr_pileup_policy: template.pr_pileup_policy,
    prompt: template.prompt || "",
    skill_name: template.skill_name || "",
    skill_args: template.skill_args || {},
    enabled: template.enabled
  }
}
