import { actionFocus } from "./accountActionFocus"
import { useActionPublisher } from "../actions/ActionScope"
import { routePrefix, withRoutePrefix } from "../lib/routing"
import { PageHeading, SectionHeading } from "../components/Heading"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { TFunction } from "i18next"
import type { FormEvent, ReactNode } from "react"
import { useEffect, useMemo, useState } from "react"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import {
  archiveRepositoryFromPath,
  createRepository,
  fetchEditRepositoryForm,
  fetchInputSource,
  fetchLinearTeams,
  fetchNewRepositoryForm,
  fetchRepositoryBranches,
  fetchRepositoryOptions,
  fetchRepositoryOwners,
  fetchRepositoryPreviewPreference,
  type GitHubRepositoryOption,
  type InsightScheduleConfigRecord,
  type InsightScheduleConfigInput,
  type InputSourceType,
  type LinearTeam,
  type PrCheckGate,
  type RepositoryFormPayload,
  type RepositoryInput,
  type RepositoryPreviewMode,
  type RepositoryReviewPolicy,
  saveInputSource,
  syncFork,
  unarchiveRepositoryFromPath,
  updateInsightScheduleConfig,
  updateRepository,
  updateRepositoryPreviewPreference
} from "../api/repositories"
import { createRepositoryFinalApprover, deleteRepositoryFinalApprover, fetchRepositoryFinalApprovers } from "../api/repositoryFinalApprovers"
import { RepositoryMembersSection } from "./RepositoryMembers"
import { ApiError } from "../api/client"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"
import { PanelMessage } from "../components/PanelMessage"
import { Button } from "../components/Button"
import { Checkbox as CheckboxPrimitive } from "../components/Checkbox"
import { Select } from "../components/Select"
import { DataTable, Form, Surface, Text } from "../components/ui"
import { useConfirm } from "../hooks/useConfirm"
import { ProviderRoutingRulesEditor } from "../components/ProviderRoutingRulesEditor"
import { QuestionEagernessFields } from "../components/QuestionEagernessFields"
import { PluginUiSlot } from "../pluginUiSlots"

const LINEAR_TEAM_LOOKUP_DEBOUNCE_MS = 400

type OwnerOption = {
  login: string
  type: "user" | "org"
}

export function RepositoryFormRoute({ mode }: { mode: "new" | "edit" }) {
  const { t } = useT("settings")
  const params = useParams()
  const location = useLocation()
  const id = params.id || ""
  const prefix = routePrefix(location.pathname)
  const form = useQuery({
    queryKey: ["repositories", mode, id],
    queryFn: () => (mode === "new" ? fetchNewRepositoryForm() : fetchEditRepositoryForm(id)),
    enabled: mode === "new" || id.length > 0,
    staleTime: 60_000
  })

  return (
    <main
      aria-label={mode === "new" ? t("repository_form.aria_new") : t("repository_form.aria_edit")}
      className="mx-auto w-full min-w-0 max-w-3xl space-y-6 overflow-x-hidden px-4 py-6 sm:p-6"
    >
      {form.isPending ? <PanelMessage>{t("repository_form.loading")}</PanelMessage> : null}
      {form.isError ? <PanelMessage tone="error">{errorMessage(form.error, t("repository_form.error_load"))}</PanelMessage> : null}
      {form.isSuccess ? <RepositoryForm key={`${mode}:${id}`} mode={mode} payload={form.data} prefix={prefix} /> : null}
    </main>
  )
}

function RepositoryForm({ mode, payload, prefix }: { mode: "new" | "edit"; payload: RepositoryFormPayload; prefix: string }) {
  const { t } = useT("settings")
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const location = useLocation()
  const { id, revision } = payload.repository
  useActionPublisher(id && revision ? { current: { type: "repository", id: String(id), revision } } : {})
  const [values, setValues] = useState<RepositoryInput>(() => inputFromPayload(payload))
  const [landingDraft, setLandingDraft] = useState<string | null>(null)
  const [repairTouched, setRepairTouched] = useState(mode === "edit")
  const [ownerMode, setOwnerMode] = useState<"select" | "manual">("manual")
  const [repoMode, setRepoMode] = useState<"select" | "manual">("manual")
  const [branchMode, setBranchMode] = useState<"select" | "manual">("manual")
  const [ownerOptions, setOwnerOptions] = useState<OwnerOption[]>([])
  const [ownerNotice, setOwnerNotice] = useState<string | null>(null)
  const [repoOptions, setRepoOptions] = useState<GitHubRepositoryOption[]>([])
  const [repoNotice, setRepoNotice] = useState<{ text: string; tone: "error" | "muted" } | null>(null)
  const [branchOptions, setBranchOptions] = useState<string[]>([])
  const [reposLoading, setReposLoading] = useState(false)
  const [branchesLoading, setBranchesLoading] = useState(false)
  const save = useMutation({
    mutationFn: () => {
      if (mode === "new") return createRepository(values)
      return updateRepository(Number(payload.repository.id), values)
    },
    onSuccess: (saved) => {
      if (mode === "edit") {
        queryClient.setQueryData<RepositoryFormPayload>(["repositories", "edit", String(payload.repository.id)], (current) =>
          current
            ? {
                ...current,
                repository: {
                  ...current.repository,
                  ...values,
                  github_owner_id: values.github_owner_id ? Number(values.github_owner_id) : null,
                  github_repository_id: values.github_repository_id ? Number(values.github_repository_id) : null
                }
              }
            : current
        )
      }
      void queryClient.invalidateQueries({ queryKey: ["repositories"] })
      navigate(withRoutePrefix(saved.redirect_to, prefix))
    }
  })

  const syncNow = useMutation({
    mutationFn: () => syncFork(Number(payload.repository.id))
  })

  const owners = useQuery({
    queryKey: ["repositories", "owners"],
    queryFn: () => fetchRepositoryOwners(),
    staleTime: 60_000
  })

  const selectedOwnerType = useMemo(() => ownerOptions.find((owner) => owner.login === values.owner)?.type || "org", [ownerOptions, values.owner])

  useEffect(() => {
    if (!location.hash) return
    document.getElementById(location.hash.slice(1))?.scrollIntoView({ block: "center" })
  }, [location.hash])

  useEffect(() => {
    if (!owners.isSuccess) return
    if (owners.data.error) {
      setOwnerNotice(ownerErrorMessage(t, owners.data.error))
      setOwnerMode("manual")
      return
    }

    const options = [
      owners.data.user ? { login: owners.data.user, type: "user" as const } : null,
      ...(owners.data.orgs || []).map((org) => ({ login: org, type: "org" as const }))
    ].filter((owner): owner is OwnerOption => owner !== null)

    setOwnerOptions(options)
    if (options.length > 0) {
      setOwnerMode("select")
      setOwnerNotice(null)
    }
  }, [owners.isSuccess, owners.data])

  useEffect(() => {
    if (ownerMode !== "select" || !values.owner) {
      setReposLoading(false)
      return
    }

    let active = true
    setReposLoading(true)
    fetchRepositoryOptions(values.owner, selectedOwnerType)
      .finally(() => {
        if (active) setReposLoading(false)
      })
      .then((data) => {
        if (!active) return
        if (data.error) {
          setRepoNotice(repoErrorMessage(t, data.error))
          setRepoMode("manual")
          setRepoOptions([])
          return
        }

        const options = (data.repos || []).map((repo) =>
          typeof repo === "string"
            ? {
                name: repo,
                github_owner_id: null,
                github_repository_id: null
              }
            : repo
        )

        setRepoOptions(options)
        setRepoNotice(null)
        if (options.length > 0) setRepoMode("select")
      })
      .catch(() => {
        if (!active) return
        setRepoNotice({ text: t("repository_form.repo_err_generic"), tone: "muted" })
        setRepoMode("manual")
        setRepoOptions([])
      })

    return () => {
      active = false
    }
  }, [ownerMode, selectedOwnerType, values.owner])

  useEffect(() => {
    if (!values.owner || !values.name) {
      setBranchesLoading(false)
      return
    }

    let active = true
    setBranchesLoading(true)
    const timer = window.setTimeout(() => {
      fetchRepositoryBranches(values.owner, values.name)
        .finally(() => {
          if (active) setBranchesLoading(false)
        })
        .then((data) => {
          if (!active) return
          if (data.error) {
            if (data.error === "not_found") setRepoNotice({ text: t("repository_form.repo_branch_not_found"), tone: "error" })
            setBranchMode("manual")
            setBranchOptions([])
            return
          }

          setRepoNotice(null)
          setBranchOptions(data.branches || [])
          if ((data.branches || []).length > 0) {
            setBranchMode("select")
            setValues((current) => ({
              ...current,
              default_branch: current.default_branch || data.default_branch || data.branches?.[0] || "main"
            }))
          }
        })
        .catch(() => {
          if (!active) return
          setBranchMode("manual")
          setBranchOptions([])
        })
    }, 350)

    return () => {
      active = false
      window.clearTimeout(timer)
    }
  }, [values.owner, values.name])

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    save.mutate()
  }

  function chooseOwner(owner: string) {
    setValues({
      ...values,
      owner,
      name: "",
      github_owner_id: "",
      github_repository_id: "",
      default_branch: "main"
    })
    setRepoOptions([])
    setBranchOptions([])
    setRepoNotice(null)
  }

  function chooseRepository(name: string) {
    const selected = repoOptions.find((repo) => repo.name === name)
    setValues({
      ...values,
      name,
      github_owner_id: selected?.github_owner_id == null ? "" : String(selected.github_owner_id),
      github_repository_id: selected?.github_repository_id == null ? "" : String(selected.github_repository_id),
      default_branch: ""
    })
    setBranchOptions([])
  }

  function updateUpstream(field: "upstream_owner" | "upstream_name" | "upstream_default_branch", value: string) {
    const next = { ...values, [field]: value }
    if (!repairTouched && next.upstream_owner.trim() && next.upstream_name.trim()) {
      next.main_branch_repair_enabled = false
    }
    setValues(next)
  }

  const selectedAutoApproveMode = payload.auto_approve_modes.find((option) => option.value === values.auto_approve_mode)
  const title =
    mode === "new"
      ? t("repository_form.heading_new")
      : t("repository_form.heading_edit", { slug: payload.repository.slug || `${payload.repository.owner}/${payload.repository.name}` })

  return (
    <>
      <header className="flex min-w-0 flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
        <PageHeading className="min-w-0 break-words [overflow-wrap:anywhere]">{title}</PageHeading>
        {mode === "edit" && payload.repository.repository_path ? (
          <Link
            className="shrink-0 text-sm text-brand dark:text-brand-emphasis underline hover:no-underline"
            to={withRoutePrefix(payload.repository.repository_path, prefix)}
          >
            {t("repository_form.back")}
          </Link>
        ) : null}
      </header>

      {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("repository_form.error_save"))}</PanelMessage> : null}
      {ownerNotice ? <PanelMessage>{ownerNotice}</PanelMessage> : null}
      {repoNotice ? <PanelMessage tone={repoNotice.tone}>{repoNotice.text}</PanelMessage> : null}

      <form className="min-w-0 space-y-5" onSubmit={submit}>
        <section className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
          <div>
            <SectionHeading>{t("repository_form.working_section")}</SectionHeading>
            <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.working_description")}</p>
          </div>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label={t("repository_form.label_working_owner")} loading={owners.isPending}>
              {ownerMode === "select" && ownerOptions.length > 0 ? (
                <SelectWithManual onManual={() => setOwnerMode("manual")} onChange={chooseOwner} value={values.owner}>
                  <option value="">{t("repository_form.select_owner")}</option>
                  {ownerOptions.map((owner) => (
                    <option key={owner.login} value={owner.login}>
                      {owner.login}
                    </option>
                  ))}
                </SelectWithManual>
              ) : (
                <Form.Input
                  className="font-mono"
                  onChange={(event) => {
                    setValues({ ...values, owner: event.target.value, github_owner_id: "", github_repository_id: "" })
                    setRepoMode("manual")
                  }}
                  required
                  type="text"
                  value={values.owner}
                />
              )}
            </Field>

            <Field label={t("repository_form.label_working_name")} loading={reposLoading}>
              {repoMode === "select" && repoOptions.length > 0 ? (
                <SelectWithManual
                  onManual={() => {
                    setRepoMode("manual")
                    setValues({ ...values, github_owner_id: "", github_repository_id: "" })
                  }}
                  onChange={chooseRepository}
                  value={values.name}
                >
                  <option value="">{t("repository_form.select_repo")}</option>
                  {repoOptions.map((repo) => (
                    <option key={repo.name} value={repo.name}>
                      {repo.name}
                    </option>
                  ))}
                </SelectWithManual>
              ) : (
                <Form.Input
                  className="font-mono"
                  onChange={(event) => setValues({ ...values, name: event.target.value, github_owner_id: "", github_repository_id: "" })}
                  required
                  type="text"
                  value={values.name}
                />
              )}
            </Field>
          </div>

          <Field label={t("repository_form.label_default_branch")} loading={branchesLoading}>
            {branchMode === "select" && branchOptions.length > 0 ? (
              <Form.Select
                className="font-mono"
                onChange={(event) => setValues({ ...values, default_branch: event.target.value })}
                required
                value={values.default_branch}
              >
                {branchOptions.map((branch) => (
                  <option key={branch} value={branch}>
                    {branch}
                  </option>
                ))}
              </Form.Select>
            ) : (
              <Form.Input
                className="font-mono"
                onChange={(event) => setValues({ ...values, default_branch: event.target.value })}
                required
                type="text"
                value={values.default_branch}
              />
            )}
          </Field>

          <Field label={t("repository_form.label_trigger")}>
            <Form.Input
              className="font-mono"
              onChange={(event) => setValues({ ...values, trigger_label: event.target.value })}
              required
              type="text"
              value={values.trigger_label}
            />
            <Form.HelpText>{t("repository_form.trigger_hint")}</Form.HelpText>
          </Field>
        </section>

        <section className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
          <div>
            <SectionHeading>{t("repository_form.upstream_section")}</SectionHeading>
            <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.upstream_description")}</p>
          </div>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label={t("repository_form.label_upstream_owner")}>
              <Form.Input
                className="font-mono"
                onChange={(event) => updateUpstream("upstream_owner", event.target.value)}
                type="text"
                value={values.upstream_owner}
              />
            </Field>

            <Field label={t("repository_form.label_upstream_name")}>
              <Form.Input
                className="font-mono"
                onChange={(event) => updateUpstream("upstream_name", event.target.value)}
                type="text"
                value={values.upstream_name}
              />
            </Field>
          </div>

          <Field label={t("repository_form.label_upstream_branch")}>
            <Form.Input
              className="font-mono"
              onChange={(event) => updateUpstream("upstream_default_branch", event.target.value)}
              type="text"
              value={values.upstream_default_branch}
            />
          </Field>
        </section>

        <section className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
          <SectionHeading>{t("repository_form.automation_section")}</SectionHeading>

          <QuestionEagernessFields
            eagerness={values.question_eagerness}
            onChange={(question_eagerness, question_answer_timeout_seconds) => setValues({ ...values, question_eagerness, question_answer_timeout_seconds })}
            timeoutSeconds={values.question_answer_timeout_seconds}
          />

          {mode === "edit" && payload.repository.id ? (
            <ProviderRoutingRulesEditor
              scope="repository"
              basePath={`/api/v1/app/repositories/${payload.repository.id}/provider_routing_rules`}
              description={t("provider_routing.repository_description")}
              options={payload.provider_routing_options}
              inheritedContext={payload.inherited_provider_routing_context}
              queryKey={["repositories", mode, String(payload.repository.id)]}
              rules={payload.provider_routing_rules}
              title={t("provider_routing.repository_title")}
            />
          ) : null}

          <Field label={t("repository_form.label_auto_approve")}>
            <Form.Select onChange={(event) => setValues({ ...values, auto_approve_mode: event.target.value })} value={values.auto_approve_mode}>
              {payload.auto_approve_modes.map((modeOption) => (
                <option key={modeOption.value} value={modeOption.value}>
                  {modeOption.label}
                </option>
              ))}
            </Form.Select>
            {selectedAutoApproveMode?.preview ? <Form.HelpText>{selectedAutoApproveMode.preview}</Form.HelpText> : null}
          </Field>

          <Checkbox
            label={t("repository_form.check_polling")}
            onChange={(checked) => setValues({ ...values, polling_enabled: checked })}
            value={values.polling_enabled}
          />
          <Checkbox
            label={t("repository_form.check_prepare")}
            onChange={(checked) => setValues({ ...values, prepare_enabled: checked })}
            value={values.prepare_enabled}
          />
          <Checkbox
            label={t("repository_form.check_cost_footer")}
            onChange={(checked) => setValues({ ...values, pr_cost_footer_enabled: checked })}
            value={values.pr_cost_footer_enabled}
          />
          <Checkbox
            id="auto-merge"
            label={t("repository_form.check_auto_merge")}
            onChange={(checked) => setValues({ ...values, auto_merge_enabled: checked })}
            value={values.auto_merge_enabled}
          />
          <Checkbox
            label={t("repository_form.check_trust_rebase")}
            onChange={(checked) => setValues({ ...values, trust_clean_rebase_grade: checked })}
            value={values.trust_clean_rebase_grade}
          />
          <Field label={t("repository_form.label_landing_concurrency")}>
            <Form.Input
              inputMode="numeric"
              max={5}
              min={1}
              onBlur={() => setLandingDraft(null)}
              onChange={(event) => {
                // Keep the raw text while editing so Backspace can empty the
                // field and multi-digit typing is not clamped mid-keystroke.
                const raw = event.target.value
                setLandingDraft(raw)
                const parsed = Number.parseInt(raw, 10)
                if (!Number.isNaN(parsed)) {
                  setValues({ ...values, landing_concurrency: Math.min(5, Math.max(1, parsed)) })
                }
              }}
              step={1}
              type="number"
              value={landingDraft ?? values.landing_concurrency}
            />
            <Form.HelpText>{t("repository_form.landing_concurrency_hint")}</Form.HelpText>
          </Field>
          <Checkbox
            label={t("repository_form.check_distributed_workflow_dag")}
            onChange={(checked) => setValues({ ...values, distributed_workflow_dag_enabled: checked })}
            value={values.distributed_workflow_dag_enabled}
          />
          <p className="-mt-2 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.distributed_workflow_dag_hint")}</p>
          <Field label={t("repository_form.label_pr_check_gate")}>
            <Select
              // Field renders its label without a `for`, so the control carries
              // its own accessible name rather than relying on proximity.
              aria-label={t("repository_form.label_pr_check_gate")}
              onChange={(event) => setValues({ ...values, pr_check_gate: event.target.value as PrCheckGate })}
              value={values.pr_check_gate}
            >
              <option value="all">{t("repository_form.pr_check_gate_all")}</option>
              <option value="own_only">{t("repository_form.pr_check_gate_own_only")}</option>
              <option value="none">{t("repository_form.pr_check_gate_none")}</option>
            </Select>
          </Field>
          <p className="-mt-2 text-xs text-gray-500 dark:text-gray-400">{t(`repository_form.pr_check_gate_hint_${values.pr_check_gate}`)}</p>
          <Checkbox
            label={t("repository_form.check_known_flaky_dismissal")}
            onChange={(checked) => setValues({ ...values, known_flaky_failure_dismissal_enabled: checked })}
            value={values.known_flaky_failure_dismissal_enabled}
          />
          {values.known_flaky_failure_dismissal_enabled ? (
            <Field label={t("repository_form.label_known_flaky_min_score")}>
              <Form.Input
                max={1}
                min={0}
                onChange={(event) => {
                  const raw = event.target.value
                  setValues({ ...values, known_flaky_failure_min_score: raw === "" ? null : Number(raw) })
                }}
                placeholder="0.1"
                step={0.05}
                type="number"
                value={values.known_flaky_failure_min_score ?? ""}
              />
              <Form.HelpText>{t("repository_form.known_flaky_min_score_hint")}</Form.HelpText>
            </Field>
          ) : null}
          <Checkbox
            label={t("repository_form.check_isolated_repro_dismissal")}
            onChange={(checked) => setValues({ ...values, isolated_repro_dismissal_enabled: checked })}
            value={values.isolated_repro_dismissal_enabled}
          />
          <Checkbox
            label={t("repository_form.check_ci_repair")}
            onChange={(checked) => setValues({ ...values, ci_repair_enabled: checked })}
            value={values.ci_repair_enabled}
          />
          <PluginUiSlot panels={payload.ui_settings} props={{ values, setValues, setRepairTouched }} />
          <Checkbox
            label={t("repository_form.check_timeout_failures")}
            onChange={(checked) => setValues({ ...values, treat_grader_timeouts_as_failures: checked })}
            value={values.treat_grader_timeouts_as_failures}
          />
          <p className="-mt-2 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.timeout_hint")}</p>

          {mode === "edit" && payload.repository.fork_syncable ? (
            <div className="space-y-2 rounded border border-gray-200 dark:border-gray-700 p-3">
              <Checkbox
                label={t("repository_form.fork_auto_sync_label")}
                onChange={(checked) => setValues({ ...values, fork_auto_sync_enabled: checked })}
                value={values.fork_auto_sync_enabled}
              />
              <p className="text-xs text-gray-500 dark:text-gray-400">{t("repository_form.fork_auto_sync_hint")}</p>
              <div className="flex items-center gap-3">
                <button
                  className="rounded border border-gray-300 px-3 py-1 text-sm hover:bg-gray-50 disabled:cursor-not-allowed disabled:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-800"
                  disabled={syncNow.isPending}
                  onClick={() => syncNow.mutate()}
                  type="button"
                >
                  {syncNow.isPending ? t("repository_form.fork_sync_syncing") : t("repository_form.fork_sync_now")}
                </button>
                {syncNow.isSuccess ? (
                  <span className="text-xs text-emerald-600 dark:text-emerald-400">{syncNow.data?.message || t("repository_form.fork_sync_started")}</span>
                ) : null}
                {syncNow.isError ? <span className="text-xs text-red-600 dark:text-red-400">{t("repository_form.fork_sync_failed")}</span> : null}
              </div>
            </div>
          ) : null}

          <Checkbox
            label={t("repository_form.check_external_pr_ingestion")}
            onChange={(checked) => setValues({ ...values, external_pr_ingestion_enabled: checked })}
            value={values.external_pr_ingestion_enabled}
          />

          <Field label={t("repository_form.label_feedback_policy")}>
            <Form.Select onChange={(event) => setValues({ ...values, feedback_policy: event.target.value })} value={values.feedback_policy}>
              <option value="confirm">{t("repository_form.feedback_confirm")}</option>
              <option value="auto">{t("repository_form.feedback_auto")}</option>
            </Form.Select>
            <Form.HelpText>{t("repository_form.feedback_hint")}</Form.HelpText>
          </Field>

          <Field label={t("repository_form.label_review_policy")}>
            <Form.Select
              onChange={(event) => setValues({ ...values, review_policy: event.target.value as RepositoryReviewPolicy })}
              value={values.review_policy}
            >
              <option value="self">{t("repository_form.review_policy_self")}</option>
              <option value="two_person">{t("repository_form.review_policy_two_person")}</option>
              <option value="final_say">{t("repository_form.review_policy_final_say")}</option>
            </Form.Select>
            <Form.HelpText>{t("repository_form.review_policy_hint")}</Form.HelpText>
          </Field>
        </section>

        <section className="space-y-3">
          <SectionHeading>{t("repository_form.credential_section")}</SectionHeading>
          <CredentialModeComparison />
        </section>

        <div className="flex items-center gap-3">
          <Button disabled={save.isPending} type="submit" variant="primary">
            {save.isPending ? t("repository_form.saving") : mode === "new" ? t("repository_form.create") : t("repository_form.save")}
          </Button>
          <Link
            className="text-sm text-gray-600 dark:text-gray-400 hover:text-gray-900 dark:hover:text-gray-100"
            to={withRoutePrefix(payload.repositories_path, prefix)}
          >
            {t("repository_form.cancel")}
          </Link>
        </div>
      </form>

      {mode === "edit" && payload.repository.id ? <RepositoryMembersSection repositoryId={payload.repository.id} /> : null}

      {mode === "edit" && payload.repository.id ? <PreviewPreferenceSection repositoryId={payload.repository.id} /> : null}

      {mode === "edit" && payload.repository.id && values.review_policy === "final_say" ? <FinalApproversSection repositoryId={payload.repository.id} /> : null}

      {mode === "edit" && payload.repository.id ? (
        <div {...actionFocus("inputSources", payload.repository.id)} className="space-y-4">
          {(payload.input_source_types || []).map((sourceType) => (
            <InputSourceSection key={sourceType.type} sourceType={sourceType} />
          ))}
        </div>
      ) : null}

      {mode === "edit" && payload.agent_insights_enabled && payload.insight_schedule_config && payload.repository.id ? (
        <InsightSchedulingSection repositoryId={payload.repository.id} initialConfig={payload.insight_schedule_config} />
      ) : null}

      {mode === "edit" ? <DangerZoneSection payload={payload} prefix={prefix} /> : null}
    </>
  )
}

function DangerZoneSection({ payload, prefix }: { payload: RepositoryFormPayload; prefix: string }) {
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const slug = payload.repository.slug || `${payload.repository.owner}/${payload.repository.name}`

  const archive = useMutation({
    mutationFn: () => archiveRepositoryFromPath(payload.app_archive_repository_path || ""),
    onSuccess: () => {
      // The archive/unarchive endpoints respond with the default
      // (unfiltered) repositories payload, which may not match whatever
      // smart folder or filters the index was last viewed under -- so
      // invalidate rather than seed the cache with a mismatched payload.
      void queryClient.invalidateQueries({ queryKey: ["repositories"] })
      navigate(withRoutePrefix(payload.repositories_path, prefix))
    }
  })

  const unarchive = useMutation({
    mutationFn: () => unarchiveRepositoryFromPath(payload.app_unarchive_repository_path || ""),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["repositories"] })
      navigate(withRoutePrefix(payload.repositories_path, prefix))
    }
  })

  async function archiveRepository() {
    if (await confirm({ message: t("repository_form.confirm_archive", { slug }), confirmLabel: t("repository_form.danger_archive"), destructive: true })) {
      archive.mutate()
    }
  }

  if (!payload.app_archive_repository_path) return null

  return (
    <Surface className="space-y-3" variant="danger">
      <div>
        <SectionHeading>{t("repository_form.danger_heading")}</SectionHeading>
        <Text className="mt-1" tone="danger" variant="caption">
          {payload.repository.archived ? t("repository_form.danger_archived_description") : t("repository_form.danger_description")}
        </Text>
      </div>

      {archive.isError ? <PanelMessage tone="error">{errorMessage(archive.error, t("repository_form.archive_failed"))}</PanelMessage> : null}
      {unarchive.isError ? <PanelMessage tone="error">{errorMessage(unarchive.error, t("repository_form.unarchive_failed"))}</PanelMessage> : null}

      {payload.repository.archived ? (
        <Button disabled={unarchive.isPending} onClick={() => unarchive.mutate()} variant="secondary">
          {unarchive.isPending ? t("repository_form.unarchiving") : t("repository_form.danger_unarchive")}
        </Button>
      ) : (
        <Button disabled={archive.isPending} onClick={archiveRepository} variant="danger">
          {archive.isPending ? t("repository_form.archiving") : t("repository_form.danger_archive")}
        </Button>
      )}
      {dialog}
    </Surface>
  )
}

// Personal setting, saved on its own: it belongs to the signed-in user, applies
// only to them, and is deliberately not part of the repository record or
// `.syrus.yml`, so repository content can never choose its own trust level.
function PreviewPreferenceSection({ repositoryId }: { repositoryId: number }) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const queryKey = ["repositories", repositoryId, "preview_preference"] as const
  const preference = useQuery({ queryKey, queryFn: () => fetchRepositoryPreviewPreference(repositoryId) })
  const save = useMutation({
    mutationFn: (mode: RepositoryPreviewMode) => updateRepositoryPreviewPreference(repositoryId, mode),
    onSuccess: (updated) => queryClient.setQueryData(queryKey, updated)
  })
  const mode = save.variables && save.isPending ? save.variables : (preference.data?.mode ?? "ask")

  return (
    <section
      className="space-y-3 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4"
      data-testid="repository-preview-preference"
    >
      <div>
        <SectionHeading>{t("repository_form.html_preview_heading")}</SectionHeading>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.html_preview_description")}</p>
      </div>
      {preference.isError ? <PanelMessage tone="error">{errorMessage(preference.error, t("repository_form.html_preview_unable_to_load"))}</PanelMessage> : null}
      {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("repository_form.html_preview_unable_to_save"))}</PanelMessage> : null}
      <Select
        aria-label={t("repository_form.html_preview_label")}
        disabled={preference.isPending || save.isPending}
        onChange={(event) => save.mutate(event.target.value as RepositoryPreviewMode)}
        value={mode}
      >
        <option value="ask">{t("repository_form.html_preview_ask")}</option>
        <option value="static">{t("repository_form.html_preview_static")}</option>
        <option value="interactive">{t("repository_form.html_preview_interactive")}</option>
      </Select>
      <p className="text-xs text-gray-500 dark:text-gray-400">{t(`repository_form.html_preview_hint_${mode}`)}</p>
    </section>
  )
}

function FinalApproversSection({ repositoryId }: { repositoryId: number }) {
  const { t } = useT("settings")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const queryKey = ["repositories", repositoryId, "final_approvers"] as const
  const [notice, setNotice] = useState<string | null>(null)
  const [email, setEmail] = useState("")

  const approvers = useQuery({
    queryKey,
    queryFn: () => fetchRepositoryFinalApprovers(repositoryId)
  })

  const create = useMutation({
    mutationFn: () => createRepositoryFinalApprover(repositoryId, email),
    onSuccess: (updated) => {
      queryClient.setQueryData(queryKey, (current: Awaited<ReturnType<typeof fetchRepositoryFinalApprovers>> | undefined) =>
        current ? { ...current, final_approvers: [...current.final_approvers, updated.final_approver] } : current
      )
      setEmail("")
      setNotice(updated.message || null)
    }
  })

  const destroy = useMutation({
    mutationFn: (finalApproverId: number) => deleteRepositoryFinalApprover(repositoryId, finalApproverId),
    onSuccess: (_updated, finalApproverId) => {
      queryClient.setQueryData(queryKey, (current: Awaited<ReturnType<typeof fetchRepositoryFinalApprovers>> | undefined) =>
        current ? { ...current, final_approvers: current.final_approvers.filter((row) => row.id !== finalApproverId) } : current
      )
      setNotice(null)
    }
  })

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    setNotice(null)
    create.mutate()
  }

  return (
    <section className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <div>
        <SectionHeading>{t("repository_form.final_approvers_heading")}</SectionHeading>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.final_approvers_description")}</p>
      </div>

      {notice ? <PanelMessage>{notice}</PanelMessage> : null}
      {approvers.isError ? (
        <PanelMessage tone="error">{errorMessage(approvers.error, t("repository_form.final_approvers_unable_to_load"))}</PanelMessage>
      ) : null}
      {create.isError ? <PanelMessage tone="error">{errorMessage(create.error, t("repository_form.final_approvers_unable_to_load"))}</PanelMessage> : null}
      {destroy.isError ? <PanelMessage tone="error">{errorMessage(destroy.error, t("repository_form.final_approvers_unable_to_load"))}</PanelMessage> : null}

      {approvers.isPending ? (
        <p className="text-sm text-gray-600 dark:text-gray-400">{t("repository_form.final_approvers_loading")}</p>
      ) : approvers.data && approvers.data.final_approvers.length === 0 ? (
        <p className="text-sm text-gray-600 dark:text-gray-400">{t("repository_form.final_approvers_empty")}</p>
      ) : approvers.data ? (
        <ul className="divide-y divide-gray-100 dark:divide-gray-800">
          {approvers.data.final_approvers.map((approver) => (
            <li className="flex items-center gap-3 py-2" key={approver.id}>
              <div className="min-w-0 flex-1">
                <div className="break-words text-sm font-medium text-gray-900 dark:text-gray-100">{approver.user.name}</div>
                <div className="break-all text-xs text-gray-500 dark:text-gray-400">{approver.user.email_address}</div>
              </div>
              <button
                className="shrink-0 rounded bg-gray-100 dark:bg-gray-800 px-2 py-1 text-xs font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-700 disabled:text-gray-300 dark:disabled:text-gray-600"
                disabled={destroy.isPending}
                onClick={async () => {
                  if (
                    await confirm({ message: t("repository_form.final_approvers_confirm_remove", { email: approver.user.email_address }), destructive: true })
                  ) {
                    destroy.mutate(approver.id)
                  }
                }}
                type="button"
              >
                {t("repository_form.final_approvers_remove")}
              </button>
            </li>
          ))}
        </ul>
      ) : null}

      <form className="flex flex-wrap items-end gap-3" onSubmit={submit}>
        <Form.Field className="w-64">
          <Form.Label>{t("repository_form.final_approvers_email_label")}</Form.Label>
          <Form.Input
            onChange={(event) => setEmail(event.target.value)}
            placeholder={t("repository_form.final_approvers_email_placeholder")}
            required
            type="email"
            value={email}
          />
        </Form.Field>
        <Button disabled={create.isPending} type="submit" variant="primary">
          {create.isPending ? t("repository_form.final_approvers_adding") : t("repository_form.final_approvers_add_btn")}
        </Button>
      </form>
      {dialog}
    </section>
  )
}

function InsightSchedulingSection({ repositoryId, initialConfig }: { repositoryId: number; initialConfig: InsightScheduleConfigRecord }) {
  const { t } = useT("settings")
  const [config, setConfig] = useState<InsightScheduleConfigInput>({
    enabled: initialConfig.enabled,
    min_jobs_since_last_run: initialConfig.min_jobs_since_last_run,
    max_jobs_since_last_run: initialConfig.max_jobs_since_last_run
  })
  const [savedConfig, setSavedConfig] = useState<InsightScheduleConfigInput>(config)
  const [validationError, setValidationError] = useState<string | null>(null)

  const save = useMutation({
    mutationFn: () => updateInsightScheduleConfig(repositoryId, config),
    onSuccess: (data) => {
      const saved = {
        enabled: data.config.enabled,
        min_jobs_since_last_run: data.config.min_jobs_since_last_run,
        max_jobs_since_last_run: data.config.max_jobs_since_last_run
      }
      setConfig(saved)
      setSavedConfig(saved)
    }
  })

  function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    setValidationError(null)
    if (config.enabled && config.min_jobs_since_last_run >= config.max_jobs_since_last_run) {
      setValidationError(t("repository_form.insight_scheduling_min_max_error"))
      return
    }
    save.mutate()
  }

  function handleDiscard() {
    setConfig({ ...savedConfig })
    setValidationError(null)
    save.reset()
  }

  return (
    <section className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <div>
        <SectionHeading>{t("repository_form.insight_scheduling_section")}</SectionHeading>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("repository_form.insight_scheduling_description")}</p>
      </div>

      <form className="space-y-4" onSubmit={handleSubmit}>
        {validationError ? <PanelMessage tone="error">{validationError}</PanelMessage> : null}
        {save.isError ? <PanelMessage tone="error">{errorMessage(save.error, t("repository_form.insight_scheduling_save_error"))}</PanelMessage> : null}
        {save.isSuccess ? <PanelMessage>{t("repository_form.insight_scheduling_saved")}</PanelMessage> : null}

        <Checkbox
          label={t("repository_form.insight_scheduling_enable")}
          onChange={(checked) => {
            setConfig({ ...config, enabled: checked })
            save.reset()
          }}
          value={config.enabled}
        />

        {config.enabled ? (
          <div className="space-y-4 pl-4 border-l-2 border-gray-200 dark:border-gray-700">
            <Field label={t("repository_form.insight_scheduling_min_jobs")}>
              <Form.Input
                min={1}
                onChange={(e) => {
                  setConfig({ ...config, min_jobs_since_last_run: parseInt(e.target.value, 10) || 1 })
                  save.reset()
                }}
                required
                type="number"
                value={config.min_jobs_since_last_run}
              />
            </Field>

            <Field label={t("repository_form.insight_scheduling_max_jobs")}>
              <Form.Input
                min={2}
                onChange={(e) => {
                  setConfig({ ...config, max_jobs_since_last_run: parseInt(e.target.value, 10) || 2 })
                  save.reset()
                }}
                required
                type="number"
                value={config.max_jobs_since_last_run}
              />
            </Field>

            <p className="text-xs text-gray-500 dark:text-gray-400">{t("repository_form.insight_scheduling_thresholds_hint")}</p>
          </div>
        ) : null}

        <div className="flex items-center gap-3">
          <Button disabled={save.isPending} type="submit" variant="primary">
            {save.isPending ? t("repository_form.insight_scheduling_saving") : t("repository_form.insight_scheduling_save")}
          </Button>
          <button className="text-sm text-gray-600 dark:text-gray-400 hover:text-gray-900 dark:hover:text-gray-100" onClick={handleDiscard} type="button">
            {t("repository_form.insight_scheduling_discard")}
          </button>
        </div>
      </form>
    </section>
  )
}

function inputFromPayload(payload: RepositoryFormPayload): RepositoryInput {
  const mainBranchHealthEnabled = payload.repository.main_branch_health_enabled
  return {
    owner: payload.repository.owner,
    name: payload.repository.name,
    default_branch: payload.repository.default_branch,
    upstream_owner: payload.repository.upstream_owner,
    upstream_name: payload.repository.upstream_name,
    upstream_default_branch: payload.repository.upstream_default_branch,
    trigger_label: payload.repository.trigger_label,
    polling_enabled: payload.repository.polling_enabled,
    prepare_enabled: payload.repository.prepare_enabled,
    pr_cost_footer_enabled: payload.repository.pr_cost_footer_enabled,
    auto_merge_enabled: payload.repository.auto_merge_enabled,
    trust_clean_rebase_grade: payload.repository.trust_clean_rebase_grade,
    landing_concurrency: payload.repository.landing_concurrency,
    pr_check_gate: payload.repository.pr_check_gate,
    known_flaky_failure_dismissal_enabled: payload.repository.known_flaky_failure_dismissal_enabled,
    known_flaky_failure_min_score: payload.repository.known_flaky_failure_min_score,
    isolated_repro_dismissal_enabled: payload.repository.isolated_repro_dismissal_enabled,
    ci_repair_enabled: payload.repository.ci_repair_enabled,
    main_branch_health_enabled: mainBranchHealthEnabled,
    main_branch_repair_enabled: mainBranchHealthEnabled && payload.repository.main_branch_repair_enabled,
    main_branch_repair_blocks_work: mainBranchHealthEnabled && payload.repository.main_branch_repair_blocks_work,
    main_branch_repair_auto_approve:
      mainBranchHealthEnabled && payload.repository.main_branch_repair_enabled && payload.repository.main_branch_repair_auto_approve,
    treat_grader_timeouts_as_failures: payload.repository.treat_grader_timeouts_as_failures,
    fork_auto_sync_enabled: payload.repository.fork_auto_sync_enabled,
    external_pr_ingestion_enabled: payload.repository.external_pr_ingestion_enabled,
    distributed_workflow_dag_enabled: payload.repository.distributed_workflow_dag_enabled,
    auto_approve_mode: payload.repository.auto_approve_mode,
    feedback_policy: payload.repository.feedback_policy,
    review_policy: payload.repository.review_policy,
    epic_dependency_policy: payload.repository.epic_dependency_policy,
    github_owner_id: payload.repository.github_owner_id == null ? "" : String(payload.repository.github_owner_id),
    github_repository_id: payload.repository.github_repository_id == null ? "" : String(payload.repository.github_repository_id),
    question_eagerness: payload.repository.question_eagerness || null,
    question_answer_timeout_seconds: payload.repository.question_answer_timeout_seconds || null
  }
}

function SelectWithManual({
  children,
  onChange,
  onManual,
  value
}: {
  children: ReactNode
  onChange: (value: string) => void
  onManual: () => void
  value: string
}) {
  const { t } = useT("settings")
  return (
    <div>
      <Form.Select className="font-mono" onChange={(event) => onChange(event.target.value)} value={value}>
        {children}
      </Form.Select>
      <button className="mt-1 text-xs text-gray-500 dark:text-gray-400 underline hover:no-underline" onClick={onManual} type="button">
        {t("repository_form.enter_manually")}
      </button>
    </div>
  )
}

// Thin adapter over the shared Checkbox primitive that keeps this file's
// existing call-site shape (`value`/`onChange(checked)` instead of the
// primitive's native `checked`/`onChange(event)`) so none of the ~14 call
// sites below need to change.
function Checkbox({ id, label, onChange, value }: { id?: string; label: string; onChange: (checked: boolean) => void; value: boolean }) {
  return <CheckboxPrimitive checked={value} id={id} label={label} onChange={(event) => onChange(event.target.checked)} />
}

function CredentialModeComparison() {
  const { t } = useT("settings")
  const rows = [
    ["All actions appear as you", "Actions appear as bot"],
    ["Cannot approve your own PRs via normal flow", "Normal GitHub approve works"],
    ["Shares your personal API rate limit", "Independent App rate limit"],
    ["Lose access if PAT rotated or revoked", "Auto-refresh; no rotation drama"]
  ]

  return (
    <DataTable.Root>
      <DataTable.Header>
        <DataTable.Row>
          <DataTable.HeadCell>{t("repository_form.pat_only")}</DataTable.HeadCell>
          <DataTable.HeadCell>{t("repository_form.app_installed")}</DataTable.HeadCell>
        </DataTable.Row>
      </DataTable.Header>
      <DataTable.Body>
        {rows.map(([pat, app]) => (
          <DataTable.Row key={pat}>
            <DataTable.Cell className="text-gray-700 dark:text-gray-300">{pat}</DataTable.Cell>
            <DataTable.Cell className="text-gray-700 dark:text-gray-300">{app}</DataTable.Cell>
          </DataTable.Row>
        ))}
      </DataTable.Body>
    </DataTable.Root>
  )
}

function InputSourceSection({ sourceType }: { sourceType: InputSourceType }) {
  const { t } = useT("settings")
  const initialSource = sourceType.source
  const [values, setValues] = useState<Record<string, string>>(() => valuesFromSourceType(sourceType))
  const [pollingEnabled, setPollingEnabled] = useState(initialSource?.polling_enabled ?? false)
  const [message, setMessage] = useState<string | null>(null)
  const [errorMsg, setErrorMsg] = useState<string | null>(null)

  const sourceQuery = useQuery({
    queryKey: ["input_source", sourceType.path],
    queryFn: () => fetchInputSource(sourceType.path || ""),
    enabled: !!sourceType.path,
    initialData: initialSource ? { input_source: initialSource } : undefined,
    staleTime: 60_000
  })

  const currentSource = sourceQuery.data?.input_source ?? initialSource

  useEffect(() => {
    const nextSource = sourceQuery.data?.input_source ?? sourceType.source
    setValues(valuesFromSourceType({ ...sourceType, source: nextSource }))
    setPollingEnabled(nextSource?.polling_enabled ?? false)
  }, [sourceType, sourceQuery.data])

  const save = useMutation({
    mutationFn: () => saveInputSource(sourceType.path || "", { polling_enabled: pollingEnabled, values }),
    onSuccess: (data) => {
      setMessage(data.message ?? t("input_sources.saved"))
      setErrorMsg(null)
      if (data.input_source) {
        setValues(valuesFromSourceType({ ...sourceType, source: data.input_source }))
        setPollingEnabled(data.input_source.polling_enabled)
      }
      sourceQuery.refetch()
    },
    onError: (error) => {
      setMessage(null)
      setErrorMsg(errorMessage(error, t("input_sources.save_error")))
    }
  })

  const plausibleApiKey = values.api_key?.startsWith("lin_api_") ? values.api_key : ""
  const debouncedApiKey = useDebouncedValue(plausibleApiKey, LINEAR_TEAM_LOOKUP_DEBOUNCE_MS)

  const teamsQuery = useQuery({
    queryKey: ["linear_teams", sourceType.type_key, safeQueryFingerprint(debouncedApiKey)],
    queryFn: () => fetchLinearTeams(debouncedApiKey),
    enabled: sourceType.schema.some((field) => field.type === "linear_team") && debouncedApiKey.length > 0,
    retry: false
  })

  const teams: LinearTeam[] = teamsQuery.data?.teams ?? []

  return (
    <section className="space-y-4 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4">
      <div>
        <SectionHeading>{sourceType.label}</SectionHeading>
        <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("input_sources.section_description")}</p>
      </div>

      {currentSource ? (
        <div className="text-xs text-gray-500 dark:text-gray-400 space-y-0.5">
          {currentSource.last_poll_started_at ? (
            <p>{t("input_sources.last_polled_at", { time: new Date(currentSource.last_poll_started_at).toLocaleString() })}</p>
          ) : null}
          <p>{t("input_sources.issues_ingested", { count: currentSource.issues_ingested_count })}</p>
        </div>
      ) : null}

      {message ? (
        <div className="rounded border border-green-200 dark:border-green-800 bg-green-50 dark:bg-green-950/40 p-3 text-sm text-green-700 dark:text-green-300">
          {message}
        </div>
      ) : null}
      {errorMsg ? (
        <div className="rounded border border-red-200 dark:border-red-800 bg-red-50 dark:bg-red-950/40 p-3 text-sm text-red-700 dark:text-red-300">
          {errorMsg}
        </div>
      ) : null}

      <div className="space-y-4">
        {sourceType.schema.map((field) => (
          <InputSourceField
            key={field.key}
            currentSource={currentSource}
            field={field}
            onChange={(value) => setValues({ ...values, [field.key]: value })}
            teams={teams}
            teamsError={teamsQuery.isError}
            teamsLoading={teamsQuery.isPending}
            value={values[field.key] || ""}
          />
        ))}

        <Checkbox label={t("input_sources.polling_enabled_label")} onChange={setPollingEnabled} value={pollingEnabled} />

        <Button
          disabled={save.isPending}
          onClick={() => {
            setMessage(null)
            setErrorMsg(null)
            save.mutate()
          }}
          variant="primary"
        >
          {save.isPending ? t("input_sources.saving") : t("input_sources.save", { source: sourceType.label })}
        </Button>
      </div>
    </section>
  )
}

function useDebouncedValue(value: string, delayMs: number): string {
  const [debouncedValue, setDebouncedValue] = useState(value)

  useEffect(() => {
    const timer = window.setTimeout(() => setDebouncedValue(value), delayMs)
    return () => window.clearTimeout(timer)
  }, [delayMs, value])

  return debouncedValue
}

function safeQueryFingerprint(value: string): string {
  let hash = 2166136261
  for (let index = 0; index < value.length; index += 1) {
    hash ^= value.charCodeAt(index)
    hash = Math.imul(hash, 16777619)
  }
  return `${value.length}:${(hash >>> 0).toString(36)}`
}

function InputSourceField({
  currentSource,
  field,
  onChange,
  teams,
  teamsError,
  teamsLoading,
  value
}: {
  currentSource: InputSourceType["source"]
  field: InputSourceType["schema"][number]
  onChange: (value: string) => void
  teams: LinearTeam[]
  teamsError: boolean
  teamsLoading: boolean
  value: string
}) {
  const { t } = useT("settings")
  if (field.type === "linear_team") {
    return (
      <Field label={field.label}>
        {teamsLoading ? (
          <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{t("input_sources.team_loading")}</p>
        ) : teamsError ? (
          <p className="mt-1 text-xs text-red-600 dark:text-red-400">{t("input_sources.team_error")}</p>
        ) : teams.length === 0 ? (
          <Form.Input className="font-mono" onChange={(e) => onChange(e.target.value)} required={field.required} type="text" value={value} />
        ) : (
          <Form.Select className="cursor-pointer" onChange={(e) => onChange(e.target.value)} required={field.required} value={value}>
            <option value="">{t("input_sources.team_placeholder")}</option>
            {teams.map((team) => (
              <option key={team.id} value={team.id}>
                {team.name}
              </option>
            ))}
          </Form.Select>
        )}
      </Field>
    )
  }

  return (
    <Field label={field.label}>
      <Form.Input
        autoComplete="off"
        className={field.type === "string" ? "font-mono" : undefined}
        onChange={(e) => onChange(e.target.value)}
        placeholder={field.type === "password" && currentSource ? t("input_sources.secret_placeholder_set") : undefined}
        required={field.required && !(field.type === "password" && currentSource)}
        type={field.type === "password" ? "password" : "text"}
        value={value}
      />
    </Field>
  )
}

function valuesFromSourceType(sourceType: InputSourceType) {
  return sourceType.schema.reduce<Record<string, string>>((values, field) => {
    const value = sourceType.source?.values?.[field.key]
    values[field.key] = value == null ? "" : String(value)
    return values
  }, {})
}

function Field({ label, children, loading = false }: { label: string; children: ReactNode; loading?: boolean }) {
  const { t } = useT("settings")
  return (
    <Form.Field>
      <Form.Label>
        {label}
        {loading ? (
          <span role="status" aria-label={t("repository_form.field_loading")} className="ml-2 inline-block align-middle">
            <svg aria-hidden="true" className="h-3.5 w-3.5 animate-spin text-text-secondary" fill="none" viewBox="0 0 24 24">
              <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" />
              <path className="opacity-75" d="M4 12a8 8 0 018-8" fill="currentColor" />
            </svg>
          </span>
        ) : null}
      </Form.Label>
      {children}
    </Form.Field>
  )
}

function ownerErrorMessage(t: TFunction, error: string) {
  if (error === "no_token") return t("repository_form.owner_err_no_token")
  if (error === "unauthorized") return t("repository_form.owner_err_unauthorized")
  return t("repository_form.owner_err_generic")
}

// Returns text + tone so the caller never has to infer severity by
// substring-matching the (now translated) message. "not found" is the
// only hard error (red); other notices are informational (muted).
function repoErrorMessage(t: TFunction, error: string): { text: string; tone: "error" | "muted" } {
  if (error === "no_token") return { text: t("repository_form.repo_err_no_token"), tone: "muted" }
  if (error === "not_found") return { text: t("repository_form.repo_err_not_found"), tone: "error" }
  return { text: t("repository_form.repo_err_generic"), tone: "muted" }
}
