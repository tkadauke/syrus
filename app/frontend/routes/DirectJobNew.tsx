import { routePrefix, withRoutePrefix } from "../lib/routing"
import { PageHeading, SectionHeading } from "../components/Heading"
import { useMutation, useQuery } from "@tanstack/react-query"
import type { DragEvent, FormEvent, ReactNode } from "react"
import { useMemo, useRef, useState } from "react"
import { Link, useLocation, useNavigate } from "react-router-dom"
import { useT } from "../hooks/useT"
import { Button } from "../components/Button"
import { Checkbox } from "../components/Checkbox"
import { Input } from "../components/Input"
import { PanelMessage } from "../components/PanelMessage"
import { NoticeToast } from "../components/NoticeToast"
import { OnboardingEmptyState, useSetupStatus } from "../components/OnboardingEmptyState"
import { Form } from "../components/ui"
import { createDirectJob, fetchDirectJobForm, fetchDirectJobPromptTemplate, type DirectJobFormPayload, type DirectJobPromptTemplate } from "../api/directJobs"
import type { ProviderRoutingOptions } from "../api/providerRoutingRules"
import { errorMessage } from "../lib/errorMessage"
import { useConfirm } from "../hooks/useConfirm"
import { providerIconSrc } from "../lib/pluginIcon"
import { QuestionEagernessFields, type QuestionEagerness } from "../components/QuestionEagernessFields"

type DirectJobFormState = {
  repositoryId: string
  agentProvider: string
  model: string
  effortLevel: string
  questionEagerness: QuestionEagerness | null
  epicId: string
  title: string
  prompt: string
  priority: string
  createMore: boolean
}

const EMPTY_PROVIDER_ROUTING_OPTIONS: ProviderRoutingOptions = { agent_providers: [], effort_levels: [] }

export function DirectJobNewRoute() {
  const { t } = useT("jobs")
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const form = useQuery({
    queryKey: ["direct_jobs", "new", location.search],
    queryFn: () => fetchDirectJobForm(location.search),
    staleTime: 5 * 60 * 1000
  })

  return (
    <main aria-label={t("aria_new_direct_job")} className="mx-auto max-w-4xl space-y-6 p-6">
      <header>
        <PageHeading>{t("direct_job_title")}</PageHeading>
        <p className="mt-1 text-sm text-gray-600 dark:text-gray-400">{t("direct_job_description")}</p>
      </header>

      {form.isPending ? <PanelMessage>{t("direct_job_loading")}</PanelMessage> : null}
      {form.isError ? <PanelMessage tone="error">{errorMessage(form.error, t("direct_job_load_error"))}</PanelMessage> : null}
      {form.isSuccess && form.data.selected_repository_id && !form.data.repositories.some((repo) => String(repo.id) === form.data.selected_repository_id) ? (
        <PanelMessage tone="error">{t("direct_job_load_error")}</PanelMessage>
      ) : form.isSuccess ? (
        <DirectJobForm key={location.search} payload={form.data} prefix={prefix} />
      ) : null}
    </main>
  )
}

function DirectJobForm({ payload, prefix }: { payload: DirectJobFormPayload; prefix: string }) {
  const navigate = useNavigate()
  const { t } = useT("jobs")
  const { confirm, dialog } = useConfirm()
  const setupStatus = useSetupStatus()
  const promptRef = useRef<HTMLTextAreaElement>(null)
  const fileInputRef = useRef<HTMLInputElement>(null)
  const templateRequestRef = useRef(0)
  const promptEditRef = useRef(0)
  const [notice, setNotice] = useState<string | null>(null)
  const [files, setFiles] = useState<File[]>([])
  const location = useLocation()
  const [values, setValues] = useState<DirectJobFormState>(() => {
    const initial = initialValues(payload)
    if (new URLSearchParams(location.search).get("operation") === "skill") initial.prompt = t("settings:repository_actions.skillPrompt")
    return initial
  })
  const [appliedTemplate, setAppliedTemplate] = useState<DirectJobPromptTemplate | null>(null)
  const providerRoutingOptions = payload.provider_routing_options || EMPTY_PROVIDER_ROUTING_OPTIONS
  const selectedRepository = useMemo(
    () => payload.repositories.find((repository) => String(repository.id) === values.repositoryId) || null,
    [payload.repositories, values.repositoryId]
  )
  const selectedProvider = useMemo(
    () => providerRoutingOptions.agent_providers.find((provider) => provider.value === values.agentProvider) || null,
    [providerRoutingOptions.agent_providers, values.agentProvider]
  )
  const save = useMutation({
    mutationFn: () => createDirectJob({ ...values, files }),
    onSuccess: (created) => {
      if (!created.create_more) {
        navigate(withRoutePrefix(created.redirect_to, prefix))
        return
      }

      setNotice(created.message || t("direct_job_created"))
      setFiles([])
      if (fileInputRef.current) fileInputRef.current.value = ""
      setValues((current) => ({
        ...current,
        title: "",
        prompt: "",
        priority: "medium",
        createMore: true
      }))
    }
  })

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    setNotice(null)
    save.mutate()
  }

  async function applyTemplate(template: DirectJobPromptTemplate) {
    const requestId = ++templateRequestRef.current
    const hasManualTitle = values.title.trim() !== "" && values.title !== (appliedTemplate?.name ?? "")
    const hasManualPrompt = values.prompt.trim() !== "" && values.prompt !== (appliedTemplate?.prompt ?? "")

    if ((hasManualTitle || hasManualPrompt) && !(await confirm({ message: t("form_template_confirm") }))) {
      return
    }

    const editVersion = promptEditRef.current
    const selectedTemplate = template.prompt ? template : { ...template, ...(await fetchDirectJobPromptTemplate(template.id)) }
    if (requestId !== templateRequestRef.current || editVersion !== promptEditRef.current) return

    setAppliedTemplate(selectedTemplate)
    setValues((current) => ({
      ...current,
      title: selectedTemplate.name,
      prompt: selectedTemplate.prompt || ""
    }))
    window.requestAnimationFrame(() => promptRef.current?.focus())
  }

  function dropFiles(event: DragEvent<HTMLDivElement>) {
    event.preventDefault()
    if (event.dataTransfer.files.length > 0) {
      setFiles(Array.from(event.dataTransfer.files))
    }
  }

  if (payload.repositories.length === 0) {
    return (
      <OnboardingEmptyState
        fallbackActionPath={payload.new_repository_path}
        fallbackActionText={t("direct_job_no_repositories_action")}
        fallbackDescription={t("direct_job_no_repositories_description")}
        fallbackTitle={t("direct_job_no_repositories_title")}
        prefix={prefix}
        setupStatus={setupStatus}
      />
    )
  }

  return (
    <form className="space-y-5" onSubmit={submit}>
      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("direct_job_create_error"))}</PanelMessage> : null}

      <section className="space-y-4 rounded border border-gray-200 bg-white p-4 dark:border-gray-700 dark:bg-gray-900">
        <SectionHeading>{t("form_section_target")}</SectionHeading>
        <div className="grid gap-4 sm:grid-cols-2">
          <Field label={t("form_repository_label")}>
            <Form.Select
              name="repository_id"
              onChange={(event) => setValues({ ...values, repositoryId: event.target.value })}
              required
              value={values.repositoryId}
            >
              <option value="">{t("form_repository_placeholder")}</option>
              {payload.repositories.map((repository) => (
                <option key={repository.id} value={repository.id}>
                  {repository.slug}
                </option>
              ))}
            </Form.Select>
          </Field>

          {payload.configured_agent_providers.length > 1 ? (
            <Field label={t("form_agent_label")}>
              <div className="flex items-center gap-2">
                {values.agentProvider || selectedRepository?.default_agent_provider ? (
                  <img
                    alt=""
                    aria-hidden="true"
                    className="h-4 w-4 shrink-0"
                    src={providerIconSrc(values.agentProvider || selectedRepository?.default_agent_provider || "")}
                  />
                ) : null}
                <Form.Select
                  name="agent_provider"
                  onChange={(event) => setValues({ ...values, agentProvider: event.target.value, model: "" })}
                  value={values.agentProvider}
                >
                  <option value="">
                    {t("form_agent_repository_default")} ({selectedRepository?.default_agent_provider_label || "default"})
                  </option>
                  {payload.configured_agent_providers.map((provider) => (
                    <option key={provider.value} value={provider.value}>
                      {provider.label}
                    </option>
                  ))}
                </Form.Select>
              </div>
            </Field>
          ) : null}
        </div>
        {values.agentProvider ? (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label={t("provider_model_label")}>
              <Form.Select name="model" onChange={(event) => setValues({ ...values, model: event.target.value })} value={values.model}>
                <option value="">{t("provider_default_model")}</option>
                {(selectedProvider?.models || []).map((model) => (
                  <option key={model.id} value={model.id}>
                    {model.label}
                  </option>
                ))}
              </Form.Select>
            </Field>
            <Field label={t("provider_effort_label")}>
              <Form.Select name="effort_level" onChange={(event) => setValues({ ...values, effortLevel: event.target.value })} value={values.effortLevel}>
                <option value="">{t("provider_default_effort")}</option>
                {providerRoutingOptions.effort_levels.map((effort) => (
                  <option key={effort.value} value={effort.value}>
                    {t(`provider_effort_level_${effort.value}`, { defaultValue: effort.label })}
                  </option>
                ))}
              </Form.Select>
            </Field>
          </div>
        ) : null}
        {payload.epic ? (
          <p className="text-sm text-gray-600 dark:text-gray-400">
            {t("form_epic_note")}{" "}
            <Link className="font-medium text-brand hover:underline" to={withRoutePrefix(`/epics/${payload.epic.id}`, prefix)}>
              {payload.epic.display_number} · {payload.epic.title}
            </Link>
          </p>
        ) : null}
      </section>

      {payload.prompt_templates.length > 0 ? (
        <section className="space-y-3">
          <SectionHeading>{t("form_section_templates")}</SectionHeading>
          <div className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
            {payload.prompt_templates.map((template) => (
              <button
                className="rounded border border-gray-200 bg-white px-3 py-2.5 text-left hover:border-brand/30 hover:bg-brand/10 focus:outline-none focus:ring-2 focus:ring-brand dark:border-gray-700 dark:bg-gray-900 dark:hover:border-brand/40 dark:hover:bg-brand/10"
                key={template.id}
                onClick={() => applyTemplate(template)}
                type="button"
              >
                <span className="block text-sm font-medium text-gray-900 dark:text-gray-100">{template.name}</span>
                <span className="mt-0.5 block text-xs leading-snug text-gray-500 dark:text-gray-400">{template.description}</span>
              </button>
            ))}
          </div>
        </section>
      ) : null}

      <section className="space-y-4 rounded border border-gray-200 bg-white p-4 dark:border-gray-700 dark:bg-gray-900">
        <SectionHeading>{t("form_section_prompt")}</SectionHeading>
        <QuestionEagernessFields
          eagerness={values.questionEagerness}
          onChange={(questionEagerness) => setValues({ ...values, questionEagerness })}
          timeoutSeconds={null}
          showTimeout={false}
        />
        <Field label={t("form_title_label")}>
          <Form.Input
            name="title"
            onChange={(event) => {
              promptEditRef.current += 1
              setValues({ ...values, title: event.target.value })
            }}
            placeholder={t("form_title_placeholder")}
            type="text"
            value={values.title}
          />
        </Field>
        <Field label={t("form_section_prompt")}>
          <Form.Textarea
            className="font-mono"
            name="prompt"
            onChange={(event) => {
              promptEditRef.current += 1
              setValues({ ...values, prompt: event.target.value })
            }}
            placeholder={t("form_prompt_placeholder")}
            ref={promptRef}
            required
            rows={10}
            value={values.prompt}
          />
        </Field>
        <Field label={t("form_priority_label")}>
          <Form.Select name="priority" onChange={(event) => setValues({ ...values, priority: event.target.value })} value={values.priority}>
            {payload.priorities.map((priority) => (
              <option key={priority.value} value={priority.value}>
                {priority.label} {priority.description ? `- ${priority.description}` : ""}
              </option>
            ))}
          </Form.Select>
        </Field>
      </section>

      <section className="space-y-4 rounded border border-gray-200 bg-white p-4 dark:border-gray-700 dark:bg-gray-900">
        <div>
          <SectionHeading>{t("section_attachments")}</SectionHeading>
          <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("form_attachments_description")}</p>
        </div>

        <div
          className="cursor-pointer rounded border border-dashed border-gray-300 px-4 py-6 text-center text-sm text-gray-500 transition-colors hover:border-brand/30 hover:bg-brand/10 dark:border-gray-700 dark:text-gray-400 dark:hover:border-brand/40 dark:hover:bg-brand/10"
          onClick={() => fileInputRef.current?.click()}
          onDragOver={(event) => event.preventDefault()}
          onDrop={dropFiles}
          onKeyDown={(event) => {
            if (event.key === "Enter" || event.key === " ") {
              event.preventDefault()
              fileInputRef.current?.click()
            }
          }}
          role="button"
          tabIndex={0}
        >
          <div className="font-medium text-gray-700 dark:text-gray-300">{t("form_drop_files")}</div>
          <div className="mt-1 text-xs">{t("form_file_types_hint")}</div>
        </div>
        <Input
          accept={payload.accepted_file_content_types.join(",")}
          className="hidden"
          multiple
          onChange={(event) => setFiles(Array.from(event.currentTarget.files || []))}
          ref={fileInputRef}
          type="file"
        />
        <div className="flex flex-wrap items-center gap-3">
          <Button onClick={() => fileInputRef.current?.click()} variant="secondary">
            {t("form_choose_files")}
          </Button>
          {files.length > 0 ? <span className="text-sm text-gray-600 dark:text-gray-400">{files.map((file) => file.name).join(", ")}</span> : null}
        </div>
      </section>

      <Checkbox
        checked={values.createMore}
        label={t("form_create_more")}
        name="create_more"
        onChange={(event) => setValues({ ...values, createMore: event.target.checked })}
      />

      <div className="flex items-center gap-3">
        <Button disabled={save.isPending} type="submit">
          {save.isPending ? t("form_creating") : t("form_create_job")}
        </Button>
        <Link
          className="text-sm text-gray-600 underline hover:no-underline dark:text-gray-400 dark:hover:text-gray-200"
          to={withRoutePrefix(payload.dashboard_jobs_path, prefix)}
        >
          {t("cancel")}
        </Link>
      </div>
      {dialog}
    </form>
  )
}

function initialValues(payload: DirectJobFormPayload): DirectJobFormState {
  return {
    repositoryId: payload.selected_repository_id || "",
    agentProvider: payload.selected_agent_provider || "",
    model: payload.selected_model || "",
    effortLevel: payload.selected_effort_level || "",
    questionEagerness: payload.selected_question_eagerness || null,
    epicId: payload.selected_epic_id || "",
    title: "",
    prompt: "",
    priority: "medium",
    createMore: payload.create_more
  }
}

function Field({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Form.Field>
      <Form.Label>{label}</Form.Label>
      {children}
    </Form.Field>
  )
}
