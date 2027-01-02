import { withActionSource } from "../api/actionSource"
import { useActionPublisher } from "@app/pluginSdk"
import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { AbsoluteTimestamp } from "@app/components/AbsoluteTimestamp"
import { PageHeading } from "@app/components/Heading"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { UseMutationResult } from "@tanstack/react-query"
import type { FormEvent, ReactNode } from "react"
import { useEffect, useState } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import { buttonClass } from "@app/lib/buttonClasses"
import { CopyableSlug } from "@app/components/CopyableSlug"
import { NoticeToast } from "@app/components/NoticeToast"
import { PanelMessage } from "@app/components/PanelMessage"
import { SlugHoverCard } from "@app/components/SlugHoverCard"
import { AdminEventLogTable, type AdminEventLogTableColumn } from "@app/components/AdminEventLogPanel"
import { Button, DataTable, DescriptionList, Form, Page, buttonClasses } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useConfirm } from "@app/hooks/useConfirm"
import {
  archiveScheduledTask,
  createScheduledTask,
  fetchNewScheduledTaskForm,
  fetchScheduledTask,
  fetchScheduledTasks,
  fetchScheduledTaskRepositoryOptions,
  fireScheduledTask,
  pauseScheduledTask,
  previewScheduledTaskSchedule,
  resumeScheduledTask,
  updateScheduledTask,
  type ScheduledTaskDetail,
  type ScheduledTaskDetailPayload,
  type ScheduledTaskInput,
  type ScheduledTaskMutationPayload,
  type ScheduledTaskOptions,
  type ScheduledTaskRepository,
  type ScheduledTasksIndexPayload,
  type ScheduledTaskRow
} from "../api/scheduledTasks"
import { fetchRepositorySkills, type SkillSummary } from "@app/api/skills"
import { initialArgs, SkillOption, SkillParameterInput } from "@app/routes/RepositorySkillNew"
import { errorMessage } from "@app/lib/errorMessage"

function fallbackOptions(t: (key: string) => string): ScheduledTaskOptions {
  return {
    kinds: ["cron", "one_shot"],
    pr_pileup_policies: ["skip", "pile", "replace"],
    auto_approve_modes: [
      { value: "never", label: t("auto_approve_never"), preview: t("auto_approve_never_preview") },
      { value: "if_graders_pass", label: t("auto_approve_graders"), preview: t("auto_approve_graders_preview") },
      {
        value: "if_graders_pass_and_tagged_safe",
        label: t("auto_approve_safe"),
        preview: t("auto_approve_safe_preview")
      }
    ]
  }
}

function localizeAutoApproveOptions(options: ScheduledTaskOptions, t: (key: string) => string): ScheduledTaskOptions {
  const localized = new Map(fallbackOptions(t).auto_approve_modes.map((option) => [option.value, option]))
  return {
    ...options,
    auto_approve_modes: options.auto_approve_modes.map((option) => localized.get(option.value) || option)
  }
}

export function ScheduledTasksIndex() {
  const { t } = useT("settings")
  usePageTitle(t("page_title_schedules"))
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const tasks = useQuery({
    queryKey: ["scheduled_tasks"],
    queryFn: fetchScheduledTasks
  })

  return (
    <Page.Root aria-label={t("scheduled_tasks.aria_index")} gutter="responsive" size="wide">
      <Page.Header className="gap-3">
        <div>
          <PageHeading>{t("scheduled_tasks.heading")}</PageHeading>
          <p className="mt-1 max-w-2xl text-sm text-gray-600 dark:text-gray-400">{t("scheduled_tasks.description")}</p>
        </div>
        <Link className={buttonClasses("primary")} to={`${tasksBase(location.pathname)}/new`}>
          {t("scheduled_tasks.new_task")}
        </Link>
      </Page.Header>

      {tasks.isPending ? <PanelMessage>{t("scheduled_tasks.loading")}</PanelMessage> : null}
      {tasks.isError ? <ScheduledTasksError error={tasks.error} /> : null}
      {tasks.isSuccess ? (
        <>
          <TaskSection
            basePath={tasksBase(location.pathname)}
            empty={t("scheduled_tasks.empty_active")}
            prefix={prefix}
            storageKey="syrus.scheduled_tasks.active.columns"
            tasks={tasks.data.active_tasks}
            title={t("scheduled_tasks.section_active")}
          />
          <TaskSection
            basePath={tasksBase(location.pathname)}
            empty={t("scheduled_tasks.empty_fired")}
            prefix={prefix}
            storageKey="syrus.scheduled_tasks.fired_one_shots.columns"
            tasks={tasks.data.fired_one_shots}
            title={t("scheduled_tasks.section_fired")}
          />
          <TaskSection
            basePath={tasksBase(location.pathname)}
            empty={t("scheduled_tasks.empty_archived")}
            prefix={prefix}
            storageKey="syrus.scheduled_tasks.archived.columns"
            tasks={tasks.data.archived_tasks}
            title={t("scheduled_tasks.section_archived")}
          />
        </>
      ) : null}
    </Page.Root>
  )
}

export function ScheduledTaskDetailRoute() {
  const { t } = useT("settings")
  const location = useLocation()
  const params = useParams()
  const id = params.id || ""
  const prefix = routePrefix(location.pathname)
  const detail = useQuery({
    queryKey: ["scheduled_tasks", id],
    queryFn: () => fetchScheduledTask(id),
    enabled: id.length > 0
  })

  return (
    <Page.Root aria-label={t("scheduled_tasks.aria_detail")} gutter="responsive" size="wide">
      {detail.isPending ? <PanelMessage>{t("scheduled_tasks.loading_detail")}</PanelMessage> : null}
      {detail.isError ? <ScheduledTasksError error={detail.error} /> : null}
      {detail.isSuccess ? <TaskDetail basePath={tasksBase(location.pathname)} payload={detail.data} prefix={prefix} /> : null}
    </Page.Root>
  )
}

export function ScheduledTaskFormRoute({ mode }: { mode: "new" | "edit" }) {
  const { t } = useT("settings")
  const { t: scheduledTasksT } = useT("scheduled_tasks")
  const location = useLocation()
  const params = useParams()
  const id = params.id || ""
  const routeRepositoryId = params.repositoryId || params.repository_id || ""
  const [pickedRepositoryId, setPickedRepositoryId] = useState("")
  const repositoryId = routeRepositoryId || pickedRepositoryId
  // The top-level /scheduled_tasks/new route has no :repositoryId param, so
  // that entry point must gate the form behind a mandatory repository pick
  // before it can even fetch the (per-repository) new-task form payload.
  const needsRepositoryPick = mode === "new" && !routeRepositoryId
  const fromTemplate = new URLSearchParams(location.search).get("from_template")
  const search = new URLSearchParams(location.search)
  const preset = search.get("preset")
  const duplicate = search.get("duplicate")
  const revision = search.get("revision")
  const followUp = search.get("follow_up")
  const basePath = tasksBase(location.pathname)

  const repositoryOptions = useQuery({
    queryKey: ["scheduled_tasks", "new_repository_options"],
    queryFn: fetchScheduledTaskRepositoryOptions,
    enabled: needsRepositoryPick && repositoryId.length === 0
  })
  const form = useQuery({
    queryKey: ["scheduled_tasks", "new", repositoryId, fromTemplate, preset, duplicate, revision],
    queryFn: () => fetchNewScheduledTaskForm(repositoryId, fromTemplate, preset, duplicate, revision),
    enabled: mode === "new" && repositoryId.length > 0
  })
  const detail = useQuery({
    queryKey: ["scheduled_tasks", id],
    queryFn: () => fetchScheduledTask(id),
    enabled: mode === "edit" && id.length > 0
  })

  const loading = mode === "new" ? form.isPending : detail.isPending
  const error = form.error || detail.error
  const initial = mode === "new" && form.data ? formInput(form.data.task) : detail.data ? detailInput(detail.data.task) : null
  if (mode === "new" && initial && followUp && /^\d{4}-\d{2}-\d{2}$/.test(followUp)) {
    initial.kind = "one_shot"
    initial.fire_at = followUp + "T09:00"
    initial.schedule_timezone = Intl.DateTimeFormat().resolvedOptions().timeZone
    initial.name = scheduledTasksT("actions.followUp")
  }
  const stale = mode === "edit" && revision && detail.data && revision !== detail.data.task.revision
  const options = localizeAutoApproveOptions(form.data?.options || detail.data?.options || fallbackOptions(scheduledTasksT), scheduledTasksT)
  const repository = form.data?.repository || detail.data?.task.repository
  const skillsRepositoryId = repository ? String(repository.id) : repositoryId
  const showRepositoryPicker = needsRepositoryPick && repositoryId.length === 0

  return (
    <Page.Root aria-label={mode === "new" ? t("scheduled_tasks.new_heading") : t("scheduled_tasks.edit_heading")} size="form">
      <Page.Header className="block">
        <PageHeading>{mode === "new" ? t("scheduled_tasks.new_heading") : t("scheduled_tasks.edit_heading")}</PageHeading>
        {repository ? <p className="mt-1 font-mono text-sm text-gray-600 dark:text-gray-400">{repository.slug}</p> : null}
      </Page.Header>

      {showRepositoryPicker ? (
        <RepositoryPicker
          error={repositoryOptions.error}
          loading={repositoryOptions.isPending}
          onSelect={setPickedRepositoryId}
          repositories={repositoryOptions.data?.repositories || []}
        />
      ) : (
        <>
          {loading ? <PanelMessage>{t("scheduled_tasks.loading_form")}</PanelMessage> : null}
          {error ? <ScheduledTasksError error={error} /> : null}
          {stale ? <PanelMessage tone="error">{scheduledTasksT("actions.stale")}</PanelMessage> : null}
          {!loading && !error && !stale && initial ? (
            <ScheduledTaskForm
              basePath={basePath}
              fromTemplate={fromTemplate}
              id={Number(id)}
              initial={initial}
              key={`${mode}:${id || repositoryId}:${fromTemplate || ""}:${preset || ""}:${duplicate}:${revision}:${followUp}`}
              mode={mode}
              options={options}
              repositoryId={repositoryId}
              skillsRepositoryId={skillsRepositoryId}
            />
          ) : null}
        </>
      )}
    </Page.Root>
  )
}

function RepositoryPicker({
  repositories,
  loading,
  error,
  onSelect
}: {
  repositories: ScheduledTaskRepository[]
  loading: boolean
  error: Error | null
  onSelect: (repositoryId: string) => void
}) {
  const { t } = useT("settings")
  const [value, setValue] = useState("")

  if (loading) return <PanelMessage>{t("scheduled_tasks.loading_form")}</PanelMessage>
  if (error) return <ScheduledTasksError error={error} />

  return (
    <form
      className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4"
      onSubmit={(event) => {
        event.preventDefault()
        if (value) onSelect(value)
      }}
    >
      <Form.Field controlId="scheduled-task-repository">
        <Form.Label>{t("scheduled_tasks.field_repository")}</Form.Label>
        <Form.Select onChange={(event) => setValue(event.target.value)} required value={value}>
          <option value="">{t("scheduled_tasks.repository_placeholder")}</option>
          {repositories.map((repository) => (
            <option key={repository.id} value={repository.id}>
              {repository.slug}
            </option>
          ))}
        </Form.Select>
      </Form.Field>
      <Button disabled={!value} type="submit" variant="primary">
        {t("scheduled_tasks.repository_continue")}
      </Button>
    </form>
  )
}

function TaskSection({
  title,
  tasks,
  empty,
  basePath,
  prefix,
  storageKey
}: {
  title: string
  tasks: ScheduledTaskRow[]
  empty: string
  basePath: string
  prefix: string
  storageKey: string
}) {
  const { t } = useT("settings")
  const columns = taskColumns({ basePath, prefix, t })

  if (tasks.length === 0) {
    return (
      <section className="rounded border border-gray-200 bg-white dark:border-gray-700 dark:bg-gray-900">
        <div className="border-b border-gray-200 px-4 py-3 dark:border-gray-700">
          <h2 className="text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{title}</h2>
        </div>
        <p className="p-4 text-sm text-gray-500 dark:text-gray-400">{empty}</p>
      </section>
    )
  }

  return (
    <AdminEventLogTable
      columns={columns}
      defaultSort={{ column: "last_fired_at", direction: "desc" }}
      getRowKey={(task) => task.id}
      localSort
      panel={{ summary: title, meta: t("scheduled_tasks.table_count", { count: tasks.length }) }}
      rows={tasks}
      storageKey={storageKey}
    />
  )
}

function taskColumns({
  basePath,
  prefix,
  t
}: {
  basePath: string
  prefix: string
  t: ReturnType<typeof useT>["t"]
}): Array<AdminEventLogTableColumn<ScheduledTaskRow>> {
  return [
    {
      key: "task",
      header: t("scheduled_tasks.col_task"),
      className: "font-medium",
      render: (task) => (
        <div className="flex items-center gap-2">
          <Link className="text-brand underline hover:no-underline dark:text-brand-emphasis" to={`${basePath}/${task.id}`}>
            {task.name}
          </Link>
          {task.system_key ? <span className="rounded bg-surface-muted px-2 py-0.5 text-xs text-text-secondary">{t("scheduled_tasks.system")}</span> : null}
        </div>
      ),
      sort: "task",
      sortValue: (task) => task.name
    },
    {
      key: "repository",
      header: t("scheduled_tasks.col_repository"),
      className: "font-mono",
      render: (task) => (
        <Link className="text-brand underline hover:no-underline dark:text-brand-emphasis" to={withRoutePrefix(task.repository_path, prefix)}>
          {task.repository_slug}
        </Link>
      ),
      sort: "repository",
      sortValue: (task) => task.repository_slug
    },
    {
      key: "schedule",
      header: t("scheduled_tasks.schedule"),
      className: "min-w-72",
      render: (task) => (
        <div>
          <div className="whitespace-nowrap">{task.schedule_label || t("scheduled_tasks.none")}</div>
          <div className="whitespace-nowrap text-xs text-text-secondary">
            {task.next_fire_at ? (
              <>
                {t("scheduled_tasks.next_run")}: <RelativeTimestamp value={task.next_fire_at} />
              </>
            ) : (
              t("scheduled_tasks.no_upcoming_run")
            )}
          </div>
        </div>
      ),
      sort: "schedule",
      sortValue: (task) => task.schedule_label || ""
    },
    { key: "state", header: t("scheduled_tasks.state"), render: (task) => <StatePill state={task.state} />, sort: "state", sortValue: (task) => task.state },
    {
      key: "last_fired_at",
      header: t("scheduled_tasks.col_last_fired"),
      className: "text-gray-500 dark:text-gray-400",
      render: (task) => <RelativeTimestamp fallback={t("scheduled_tasks.never")} value={task.last_fired_at} />,
      sort: "last_fired_at",
      sortValue: (task) => task.last_fired_at || ""
    },
    {
      key: "actions",
      header: <span className="sr-only">{t("scheduled_tasks.actions")}</span>,
      label: t("scheduled_tasks.actions"),
      align: "right",
      pin: "end",
      render: (task) => (
        <Link className="text-brand underline hover:no-underline dark:text-brand-emphasis" to={`${basePath}/${task.id}`}>
          {t("scheduled_tasks.open")}
        </Link>
      ),
      required: true
    }
  ]
}

function TaskDetail({ payload, basePath, prefix }: { payload: ScheduledTaskDetailPayload; basePath: string; prefix: string }) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const task = payload.task
  useActionPublisher({ current: task.revision ? { type: "scheduled_task", id: String(task.id), revision: task.revision } : undefined })
  const [notice, setNotice] = useState<string | null>(payload.message || null)

  const command = useMutation({
    mutationFn: (action: "pause" | "resume" | "fire") => {
      if (action === "pause") return pauseScheduledTask(payload.task.id)
      if (action === "resume") return resumeScheduledTask(payload.task.id)
      return fireScheduledTask(payload.task.id)
    },
    onSuccess: (updated) => {
      setNotice(updated.message || null)
      queryClient.setQueryData<ScheduledTaskDetailPayload>(["scheduled_tasks", String(updated.task.id)], (current) =>
        current ? { ...current, task: updated.task, message: updated.message } : current
      )
      updateScheduledTaskIndex(queryClient, updated.task)
    }
  })
  const archive = useMutation({
    mutationFn: () => archiveScheduledTask(payload.task.id),
    onSuccess: (updated) => {
      updateScheduledTaskIndex(queryClient, updated.task)
      navigate(basePath)
    }
  })

  return (
    <>
      <Page.Header className="flex-col gap-3 sm:flex-row">
        <div>
          <div className="flex flex-wrap items-center gap-3">
            <PageHeading>{payload.task.name}</PageHeading>
            <StatePill state={payload.task.state} />
            {payload.task.system_key ? (
              <span className="rounded bg-surface-muted px-2 py-0.5 text-xs text-text-secondary">{t("scheduled_tasks.system")}</span>
            ) : null}
          </div>
          <p className="mt-1 font-mono text-sm text-gray-600 dark:text-gray-400">
            <Link
              className="text-brand underline hover:no-underline dark:text-brand-emphasis"
              to={withRoutePrefix(payload.task.repository.repository_path, prefix)}
            >
              {payload.task.repository.slug}
            </Link>
          </p>
        </div>
        <TaskActions archive={archive} basePath={basePath} command={command} task={payload.task} />
      </Page.Header>

      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {command.isError ? <PanelMessage tone="error">{errorMessage(command.error, t("scheduled_tasks.error_update"))}</PanelMessage> : null}
      {archive.isError ? <PanelMessage tone="error">{errorMessage(archive.error, t("scheduled_tasks.error_archive"))}</PanelMessage> : null}

      <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
        <h2 className="mb-3 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("scheduled_tasks.schedule")}</h2>
        <DescriptionList.Root>
          <DescriptionList.Item label={t("scheduled_tasks.field_kind")}>{payload.task.kind}</DescriptionList.Item>
          <DescriptionList.Item label={t("scheduled_tasks.field_schedule")}>
            {payload.task.schedule_explanation || payload.task.cron_expression || t("scheduled_tasks.none")}
          </DescriptionList.Item>
          <DescriptionList.Item descriptionClassName="font-mono text-xs" label={t("scheduled_tasks.cron_expression_label")}>
            {payload.task.schedule_expression || payload.task.cron_expression || t("scheduled_tasks.none")}
          </DescriptionList.Item>
          <DescriptionList.Item label={t("scheduled_tasks.field_timezone")}>{payload.task.schedule_timezone || t("scheduled_tasks.none")}</DescriptionList.Item>
          <DescriptionList.Item label={t("scheduled_tasks.field_fire_at")}>
            <AbsoluteTimestamp fallback={t("scheduled_tasks.none")} value={payload.task.fire_at} />
          </DescriptionList.Item>
          <DescriptionList.Item label={t("scheduled_tasks.field_next_fire")}>
            <AbsoluteTimestamp fallback={t("scheduled_tasks.none")} value={payload.task.next_fire_at} />
          </DescriptionList.Item>
          <DescriptionList.Item label={t("scheduled_tasks.field_pileup")}>{payload.task.pr_pileup_policy}</DescriptionList.Item>
          <DescriptionList.Item label={t("scheduled_tasks.field_auto_approve")}>{payload.task.auto_approve_preview}</DescriptionList.Item>
        </DescriptionList.Root>
      </section>

      <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
        <h2 className="mb-2 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">
          {payload.task.skill_name ? t("scheduled_tasks.skill_heading") : t("scheduled_tasks.prompt_heading")}
        </h2>
        {payload.task.skill_name ? (
          <div className="space-y-2 text-sm">
            <p className="font-mono">{payload.task.skill_name}</p>
            {Object.keys(payload.task.skill_args).length > 0 ? (
              <pre className="whitespace-pre-wrap rounded border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 p-3 font-mono text-xs">
                {JSON.stringify(payload.task.skill_args, null, 2)}
              </pre>
            ) : null}
          </div>
        ) : (
          <pre className="whitespace-pre-wrap rounded border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 p-3 font-mono text-xs">
            {payload.task.prompt}
          </pre>
        )}
      </section>

      <RecentJobs jobs={payload.recent_jobs} />
    </>
  )
}

function TaskActions({
  task,
  basePath,
  command,
  archive
}: {
  task: ScheduledTaskDetail
  basePath: string
  command: UseMutationResult<ScheduledTaskMutationPayload, Error, "pause" | "resume" | "fire">
  archive: UseMutationResult<ScheduledTaskMutationPayload, Error, void>
}) {
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  return (
    <div className="flex flex-wrap items-center gap-2">
      {task.editable ? (
        <Link className={buttonClasses("secondary")} to={`${basePath}/${task.id}/edit`}>
          {t("scheduled_tasks.action_edit")}
        </Link>
      ) : null}
      {task.pausable ? (
        <Button disabled={command.isPending} onClick={() => command.mutate("pause")} variant="secondary">
          {t("scheduled_tasks.action_pause")}
        </Button>
      ) : null}
      {task.resumable ? (
        <Button disabled={command.isPending} onClick={() => command.mutate("resume")} variant="secondary">
          {t("scheduled_tasks.action_resume")}
        </Button>
      ) : null}
      {task.fireable ? (
        <Button disabled={command.isPending} onClick={() => command.mutate("fire")} variant="secondary">
          {t("scheduled_tasks.action_fire")}
        </Button>
      ) : null}
      {task.editable ? (
        <button
          className={buttonClass("danger-outline")}
          disabled={archive.isPending}
          onClick={async () => {
            if (await confirm({ message: t("scheduled_tasks.confirm_archive"), destructive: true })) archive.mutate()
          }}
          type="button"
        >
          {t("scheduled_tasks.action_archive")}
        </button>
      ) : null}
      {dialog}
    </div>
  )
}

function RecentJobs({ jobs }: { jobs: ScheduledTaskDetailPayload["recent_jobs"] }) {
  const { t } = useT("settings")
  return (
    <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <h2 className="mb-3 text-sm font-semibold uppercase text-gray-500 dark:text-gray-400">{t("scheduled_tasks.recent_jobs")}</h2>
      {jobs.length === 0 ? (
        <p className="text-sm text-gray-600 dark:text-gray-400">{t("scheduled_tasks.no_jobs")}</p>
      ) : (
        <DataTable.Root density="compact" wrapperClassName="rounded-none border-0">
          <DataTable.Header>
            <DataTable.Row>
              <DataTable.HeadCell>{t("scheduled_tasks.col_job")}</DataTable.HeadCell>
              <DataTable.HeadCell>{t("scheduled_tasks.state")}</DataTable.HeadCell>
              <DataTable.HeadCell>{t("scheduled_tasks.col_pr")}</DataTable.HeadCell>
              <DataTable.HeadCell>{t("scheduled_tasks.col_created")}</DataTable.HeadCell>
            </DataTable.Row>
          </DataTable.Header>
          <DataTable.Body>
            {jobs.map((job) => (
              <DataTable.Row key={job.id}>
                <DataTable.Cell>
                  <SlugHoverCard id={job.id} kind="job">
                    <CopyableSlug slug={`JOB-${job.id}`} />
                  </SlugHoverCard>
                </DataTable.Cell>
                <DataTable.Cell>{job.closure_reason || job.state}</DataTable.Cell>
                <DataTable.Cell>{job.pr_number || job.external_pr_number || t("scheduled_tasks.none")}</DataTable.Cell>
                <DataTable.Cell className="text-gray-500 dark:text-gray-400">
                  <RelativeTimestamp value={job.created_at} />
                </DataTable.Cell>
              </DataTable.Row>
            ))}
          </DataTable.Body>
        </DataTable.Root>
      )}
    </section>
  )
}

function ScheduledTaskForm({
  mode,
  id,
  repositoryId,
  skillsRepositoryId,
  fromTemplate,
  initial,
  options,
  basePath
}: {
  mode: "new" | "edit"
  id: number
  repositoryId: string
  skillsRepositoryId: string
  fromTemplate: string | null
  initial: ScheduledTaskInput
  options: ScheduledTaskOptions
  basePath: string
}) {
  const { t } = useT("settings")
  const { t: tJobs } = useT("jobs")
  const { t: scheduleLabels } = useT("scheduled_tasks")
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const [values, setValues] = useState<ScheduledTaskInput>(initial)
  const [taskSource, setTaskSource] = useState<"prompt" | "skill">(initial.skill_name ? "skill" : "prompt")
  const skills = useQuery({
    queryKey: ["repositories", skillsRepositoryId, "skills"],
    queryFn: () => fetchRepositorySkills(skillsRepositoryId),
    enabled: taskSource === "skill" && skillsRepositoryId.length > 0
  })
  const selectedSkill = skills.data?.skills.find((skill) => skill.name === values.skill_name) || null

  function selectTaskSource(source: "prompt" | "skill") {
    setTaskSource(source)
    if (source === "prompt") setValues((current) => ({ ...current, skill_name: "", skill_args: {} }))
  }

  function selectSkill(skill: SkillSummary) {
    setValues((current) => ({ ...current, skill_name: skill.name, skill_args: initialArgs(skill) }))
  }

  const { search } = useLocation()
  const save = useMutation({
    mutationFn: (structuredIntent: Record<string, unknown> | null) =>
      mode === "new"
        ? createScheduledTask(repositoryId, withActionSource(submitInput(values, structuredIntent), search), fromTemplate)
        : updateScheduledTask(id, withActionSource(submitInput(values, structuredIntent), search)),
    onSuccess: (payload) => {
      void queryClient.invalidateQueries({ queryKey: ["scheduled_tasks"] })
      navigate(`${basePath}/${payload.task.id}`)
    }
  })
  const preview = useMutation({
    mutationFn: previewScheduledTaskSchedule
  })
  // A duplicate retains the saved rule until its cadence changes. Re-parsing
  // assisted text could display a different schedule from the one being copied.
  const savedCadence =
    new URLSearchParams(search).has("duplicate") &&
    initial.kind === "cron" &&
    values.schedule_input === initial.schedule_input &&
    values.schedule_timezone === initial.schedule_timezone
  const previewMatchesInput =
    !savedCadence && preview.data?.schedule_input === values.schedule_input && preview.data?.schedule_timezone === values.schedule_timezone
  const previewErrors = previewMatchesInput ? preview.data?.errors || [] : []
  const previewExplanation = savedCadence ? initial.schedule_explanation : previewMatchesInput ? preview.data?.schedule_explanation : null
  const previewSource = previewMatchesInput ? preview.data?.source : null

  useEffect(() => {
    if (savedCadence || values.kind !== "cron" || !values.schedule_input.trim()) return

    const timer = window.setTimeout(() => preview.mutate({ scheduleInput: values.schedule_input, scheduleTimezone: values.schedule_timezone }), 300)
    return () => window.clearTimeout(timer)
  }, [savedCadence, values.kind, values.schedule_input, values.schedule_timezone])

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    save.mutate(previewMatchesInput ? (preview.data?.structured_intent ?? null) : null)
  }

  const autoApproval = options.auto_approve_modes.find((option) => option.value === values.auto_approve_mode)

  return (
    <form className="space-y-5" onSubmit={submit}>
      {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("scheduled_tasks.error_save"))}</PanelMessage> : null}
      <Form.Field controlId="scheduled-task-name">
        <Form.Label>{t("scheduled_tasks.name")}</Form.Label>
        <Form.Input onChange={(event) => setValues({ ...values, name: event.target.value })} type="text" value={values.name} />
      </Form.Field>
      <Form.Field controlId="scheduled-task-kind">
        <Form.Label>{t("scheduled_tasks.field_kind")}</Form.Label>
        <Form.Select onChange={(event) => setValues({ ...values, kind: event.target.value })} value={values.kind}>
          {options.kinds.map((kind) => (
            <option key={kind} value={kind}>
              {kind}
            </option>
          ))}
        </Form.Select>
      </Form.Field>
      {values.kind === "one_shot" ? (
        <Form.Field controlId="scheduled-task-fire-at">
          <Form.Label>{t("scheduled_tasks.field_fire_at")}</Form.Label>
          <Form.Input onChange={(event) => setValues({ ...values, fire_at: event.target.value })} type="datetime-local" value={values.fire_at} />
          <Form.HelpText>{scheduleLabels("actions.zone", { zone: Intl.DateTimeFormat().resolvedOptions().timeZone })}</Form.HelpText>
        </Form.Field>
      ) : (
        <>
          <Form.Field controlId="scheduled-task-schedule">
            <Form.Label>{t("scheduled_tasks.field_schedule")}</Form.Label>
            <Form.Input
              onChange={(event) => setValues({ ...values, schedule_input: event.target.value, cron_expression: event.target.value })}
              placeholder={t("scheduled_tasks.schedule_placeholder")}
              type="text"
              value={values.schedule_input}
            />
            <SchedulePreviewState errors={previewErrors} explanation={previewExplanation} loading={!savedCadence && preview.isPending} source={previewSource} />
            <Form.HelpText>{t("scheduled_tasks.schedule_help")}</Form.HelpText>
          </Form.Field>
          <Form.Field controlId="scheduled-task-timezone">
            <Form.Label>{t("scheduled_tasks.field_timezone")}</Form.Label>
            <Form.Input onChange={(event) => setValues({ ...values, schedule_timezone: event.target.value })} type="text" value={values.schedule_timezone} />
          </Form.Field>
        </>
      )}
      <Form.Field controlId="scheduled-task-pileup">
        <Form.Label>{t("scheduled_tasks.field_pileup")}</Form.Label>
        <Form.Select onChange={(event) => setValues({ ...values, pr_pileup_policy: event.target.value })} value={values.pr_pileup_policy}>
          {options.pr_pileup_policies.map((policy) => (
            <option key={policy} value={policy}>
              {policy}
            </option>
          ))}
        </Form.Select>
      </Form.Field>
      <Form.Field controlId="scheduled-task-auto-approve">
        <Form.Label>{t("scheduled_tasks.field_auto_approve")}</Form.Label>
        <Form.Select onChange={(event) => setValues({ ...values, auto_approve_mode: event.target.value })} value={values.auto_approve_mode}>
          {options.auto_approve_modes.map((option) => (
            <option key={option.value} value={option.value}>
              {option.label}
            </option>
          ))}
        </Form.Select>
        {autoApproval?.preview ? <Form.HelpText>{autoApproval.preview}</Form.HelpText> : null}
      </Form.Field>
      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-text-primary">{t("scheduled_tasks.field_task_source")}</legend>
        <div className="flex gap-4 text-sm text-text-primary">
          <label className="flex w-auto items-center gap-2">
            <input
              checked={taskSource === "prompt"}
              className="h-4 w-4 accent-brand"
              name="scheduled-task-source"
              onChange={() => selectTaskSource("prompt")}
              type="radio"
              value="prompt"
            />
            {t("scheduled_tasks.task_source_prompt")}
          </label>
          <label className="flex w-auto items-center gap-2">
            <input
              checked={taskSource === "skill"}
              className="h-4 w-4 accent-brand"
              name="scheduled-task-source"
              onChange={() => selectTaskSource("skill")}
              type="radio"
              value="skill"
            />
            {t("scheduled_tasks.task_source_skill")}
          </label>
        </div>
      </fieldset>
      {taskSource === "prompt" ? (
        <Form.Field controlId="scheduled-task-prompt">
          <Form.Label>{t("scheduled_tasks.prompt_heading")}</Form.Label>
          <Form.Textarea className="font-mono" onChange={(event) => setValues({ ...values, prompt: event.target.value })} rows={8} value={values.prompt} />
        </Form.Field>
      ) : (
        <>
          {skills.isPending ? <PanelMessage>{tJobs("skill_job_loading")}</PanelMessage> : null}
          {skills.isError ? <PanelMessage tone="error">{errorMessage(skills.error, tJobs("skill_job_load_error"))}</PanelMessage> : null}
          {skills.data && skills.data.skills.length === 0 ? <PanelMessage>{tJobs("skill_job_no_skills")}</PanelMessage> : null}
          {skills.data && skills.data.skills.length > 0 ? (
            <>
              <FormBlock label={tJobs("skill_job_section_pick")}>
                <div className="space-y-2">
                  {skills.data.skills.map((skill) => (
                    <SkillOption key={skill.name} onSelect={() => selectSkill(skill)} selected={skill.name === values.skill_name} skill={skill} />
                  ))}
                </div>
              </FormBlock>
              {selectedSkill && selectedSkill.parameters.length > 0 ? (
                <FormBlock label={tJobs("skill_job_section_parameters")}>
                  <div className="space-y-4">
                    {selectedSkill.parameters.map((field) => (
                      <SkillParameterInput
                        field={field}
                        key={field.key}
                        onChange={(value) => setValues((current) => ({ ...current, skill_args: { ...current.skill_args, [field.key]: value } }))}
                        value={values.skill_args[field.key]}
                      />
                    ))}
                  </div>
                </FormBlock>
              ) : null}
            </>
          ) : null}
        </>
      )}
      <div className="flex items-center gap-3">
        <Button disabled={save.isPending || (taskSource === "skill" && !values.skill_name)} type="submit" variant="primary">
          {save.isPending ? t("scheduled_tasks.saving") : mode === "new" ? t("scheduled_tasks.create_task") : t("scheduled_tasks.save")}
        </Button>
        <Link
          className="text-sm text-gray-600 dark:text-gray-400 hover:text-gray-900 dark:hover:text-gray-100"
          to={mode === "new" ? basePath : `${basePath}/${id}`}
        >
          {t("scheduled_tasks.cancel")}
        </Link>
      </div>
    </form>
  )
}

function updateScheduledTaskIndex(queryClient: ReturnType<typeof useQueryClient>, task: ScheduledTaskDetail) {
  queryClient.setQueryData<ScheduledTasksIndexPayload>(["scheduled_tasks"], (current) => {
    if (!current) return current

    const row: ScheduledTaskRow = {
      id: task.id,
      name: task.name,
      state: task.state,
      repository_id: task.repository.id,
      repository_slug: task.repository.slug,
      repository_path: task.repository.repository_path,
      schedule_label: task.schedule_label,
      next_fire_at: task.next_fire_at,
      last_fired_at: task.last_fired_at,
      system_key: task.system_key,
      scheduled_task_path: task.scheduled_task_path
    }
    const withoutTask = (rows: ScheduledTaskRow[]) => rows.filter((candidate) => candidate.id !== task.id)
    const activeTasks = withoutTask(current.active_tasks)
    const firedOneShots = withoutTask(current.fired_one_shots)
    const archivedTasks = withoutTask(current.archived_tasks)

    if (task.archived) archivedTasks.unshift(row)
    else if (task.state === "fired") firedOneShots.unshift(row)
    else activeTasks.push(row)

    return { ...current, active_tasks: activeTasks, fired_one_shots: firedOneShots, archived_tasks: archivedTasks }
  })
}

function FormBlock({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="space-y-2">
      <p className="text-sm font-medium text-text-primary">{label}</p>
      {children}
    </div>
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
  if (loading) return <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("scheduled_tasks.preview_loading")}</p>
  if (errors.length > 0) return <p className="mt-1 text-xs text-red-600 dark:text-red-400">{errors.join(", ")}</p>
  if (explanation) {
    return (
      <p className="mt-1 text-xs text-emerald-700 dark:text-emerald-300">
        {explanation}
        {source === "structured_intent" ? <span className="ml-1 text-success">{t("scheduled_tasks.preview_via_ai")}</span> : null}
      </p>
    )
  }
  return null
}

function StatePill({ state }: { state: string }) {
  const styles: Record<string, string> = {
    scheduled: "bg-green-100 dark:bg-green-950/40 text-green-700 dark:text-green-300",
    paused: "bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-400",
    auto_paused: "bg-red-100 dark:bg-red-950/40 text-red-700 dark:text-red-300",
    fired: "bg-info/10 text-info"
  }
  return <span className={`inline-block rounded px-2 py-0.5 text-xs font-medium ${styles[state] || "bg-surface-muted text-text-secondary"}`}>{state}</span>
}

function ScheduledTasksError({ error }: { error: Error }) {
  const { t } = useT("settings")
  return <PanelMessage tone="error">{errorMessage(error, t("scheduled_tasks.error_load"))}</PanelMessage>
}

function tasksBase(pathname: string) {
  return `${routePrefix(pathname)}/scheduled_tasks`
}

function formInput(input: ScheduledTaskInput): ScheduledTaskInput {
  return {
    name: input.name || "",
    prompt: input.prompt || "",
    skill_name: input.skill_name || "",
    skill_args: input.skill_args || {},
    kind: input.kind || "cron",
    cron_expression: input.cron_expression || "0 9 * * 1",
    schedule_input: input.schedule_input || input.cron_expression || "Every Monday at 9:00 AM",
    schedule_expression: input.schedule_expression || "",
    schedule_explanation: input.schedule_explanation,
    schedule_timezone: input.schedule_timezone || "UTC",
    fire_at: toDatetimeLocal(input.fire_at),
    pr_pileup_policy: input.pr_pileup_policy || "skip",
    auto_approve_mode: input.auto_approve_mode || "never"
  }
}

function detailInput(task: ScheduledTaskDetail): ScheduledTaskInput {
  return formInput({
    name: task.name,
    prompt: task.prompt,
    skill_name: task.skill_name || "",
    skill_args: task.skill_args || {},
    kind: task.kind,
    cron_expression: task.cron_expression || "",
    schedule_input: task.schedule_input || task.cron_expression || "",
    schedule_expression: task.schedule_expression || "",
    schedule_timezone: task.schedule_timezone || "UTC",
    fire_at: task.fire_at || "",
    pr_pileup_policy: task.pr_pileup_policy,
    auto_approve_mode: task.auto_approve_mode
  })
}

function submitInput(values: ScheduledTaskInput, structuredIntent: Record<string, unknown> | null): ScheduledTaskInput {
  const isSkillTask = values.skill_name.trim().length > 0
  return {
    ...values,
    cron_expression: values.kind === "cron" ? values.cron_expression : "",
    schedule_input: values.kind === "cron" ? values.schedule_input : "",
    fire_at: values.kind === "one_shot" ? toISOString(values.fire_at) : "",
    structured_intent: values.kind === "cron" ? structuredIntent : null,
    prompt: isSkillTask ? "" : values.prompt,
    skill_args: isSkillTask ? values.skill_args : {}
  }
}

function toDatetimeLocal(value: string | null) {
  if (!value) return ""
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return value
  const pad = (number: number) => String(number).padStart(2, "0")
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}`
}

function toISOString(value: string) {
  if (!value) return ""
  const date = new Date(value)
  return Number.isNaN(date.getTime()) ? value : date.toISOString()
}
