import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { useEffect, useRef, useState } from "react"
import { createRoot } from "react-dom/client"
import type { Flow, Result } from "../../../actions/types"
import { getJson, postJson } from "../../../api/client"
import type { WorkflowAgentQuestion } from "../../../api/agentQuestions"
import type { JobUnlandPlan } from "../../../api/jobs"
import { Input } from "../../../components/Input"
import { Select } from "../../../components/Select"
import { Modal } from "../../../components/Modal"
import { Button } from "../../../components/ui"
import { UnlandPlanConfirmation } from "../../../components/UnlandPlanConfirmation"
import { useT } from "../../../hooks/useT"
import { errorMessage } from "../../../lib/errorMessage"
import { AgentQuestions } from "../../chat/AgentQuestions"
import type { JobKey, Options, Workflow } from "./workflow"

type ReviewedPlan = JobUnlandPlan & { review?: string }
type Props = { work: Workflow; command: JobKey; flow: Flow; options: Options }
type Finish = (result: Result) => void
const searchable = ["owner", "addDependency", "addEpicDependency", "assignEpic", "replace", "removeTag"]
const hints: Partial<Record<JobKey, string>> = {
  removeDependency: "removeHint",
  removeEpicDependency: "removeHint",
  stack: "stackHint",
  valid: "validHint",
  track: "trackHint",
  removeEpic: "epicHint",
  replace: "replaceHint",
  detach: "detachHint",
  discussion: "discussionHint",
  feedback: "feedbackHint",
  release: "releaseHint"
}
const field = "w-full rounded-md border border-border bg-surface px-3 py-2 text-sm text-text-primary"

// Explicit targets can be chosen outside the Job route. Keep their form alive
// only for the lifetime of the originating ActionClient invocation.
export function openJobAction(props: Props): Promise<Result> {
  return new Promise((resolve) => {
    const root = createRoot(document.createElement("div"))
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const cancel = () => finish({ status: "cancelled" })
    const finish: Finish = (result) => {
      props.work.signal.removeEventListener("abort", cancel)
      root.unmount()
      client.clear()
      resolve(result)
    }
    props.work.signal.addEventListener("abort", cancel, { once: true })
    root.render(
      <QueryClientProvider client={client}>
        <JobActionDialog {...props} finish={finish} />
      </QueryClientProvider>
    )
  })
}

function Reversal({ plan }: { plan: JobUnlandPlan }) {
  const { t } = useT("jobs")
  const details = [
    t("unland_confirm_commits", { commits: plan.commits.join(", ") }),
    t("unland_confirm_files", { files: plan.files.join(", ") }),
    t("unland_confirm_dependents", { dependents: plan.dependents.join(", ") || t("none") }),
    t("unland_confirm_deployment", {
      stages:
        Object.entries(plan.deployment_stages)
          .map(([job, stages]) => job + " · " + stages.join(", "))
          .join("; ") || t("none")
    }),
    t("unland_confirm_graders", { graders: plan.graders.join(", ") || t("none") })
  ]
  return (
    <UnlandPlanConfirmation
      subject={t("unland_confirm_subject", { subject: plan.subject })}
      details={details}
      deploymentWarning={t("unland_confirm_deploy_warning")}
      warnings={plan.warnings.map((warnings) => t("unland_confirm_warnings", { warnings }))}
    />
  )
}

export function JobActionDialog({ command, options, work, flow, finish }: Props & { finish: Finish }) {
  const { t } = useT("jobs")
  const label = t("collaboration." + command)
  const [query, setQuery] = useState("")
  const [choices, setChoices] = useState(() => {
    if (command === "track" && options.choices && options.current) {
      const reset: [string, string] = ["", t("collaboration.defaultTrack")]
      return [...options.choices, reset]
    }
    return options.choices
  })
  const [remove, setRemove] = useState("")
  const [files, setFiles] = useState<File[]>([])
  const [value, setValue] = useState(() => {
    if (command === "failure") return t("collaboration.prompt", { job: options.slug }) + (options.run ? " RUN-" + options.run : "")
    if (command === "removeEpic") return String(options.choices?.[0]?.[0] ?? "")
    return ""
  })
  const [plan, setPlan] = useState<ReviewedPlan>()
  const [questions, setQuestions] = useState<WorkflowAgentQuestion[]>()
  const [review, setReview] = useState(false)
  const [error, setError] = useState("")
  const [busy, setBusy] = useState(false)
  const pending = useRef(false)
  const reversal = command === "unland" || command === "plan"
  const readOnly = command === "plan" || command === "stuck"
  const text = ["feedback", "discussion", "failure", "addTag"].includes(command)
  const cancel = () => {
    if (!pending.current) finish({ status: "cancelled" })
  }
  const back = () => (review ? setReview(false) : cancel())
  const failure = t("command_error")

  useEffect(() => {
    const controller = new AbortController()
    const signal = AbortSignal.any([controller.signal, work.signal])
    const fail = (err: unknown) => {
      if (!signal.aborted) setError(errorMessage(err, failure))
    }
    if (reversal)
      getJson<ReviewedPlan>(work.base + "/unland" + work.guard, { signal })
        .then((data) => {
          if (!signal.aborted) setPlan(data)
        })
        .catch(fail)
    if (command === "answer")
      getJson<{ questions: WorkflowAgentQuestion[] }>("/api/v1/app/agent_questions?job_id=" + work.target.id, { signal })
        .then((data) => {
          if (!signal.aborted) setQuestions(data.questions.filter((q) => String(q.job_id) === work.target.id))
        })
        .catch(fail)
    return () => controller.abort()
  }, [work, command, reversal, failure])

  useEffect(() => {
    if (!query) return
    const controller = new AbortController()
    const signal = AbortSignal.any([controller.signal, work.signal])
    const timer = setTimeout(() => {
      work
        .options(query, signal)
        .then((data) => {
          if (!signal.aborted) setChoices(data.choices)
        })
        .catch((err) => {
          // handled-error-expected: the API client reports failures, keep the picker open to show the error.
          if (!signal.aborted) setError(errorMessage(err, failure))
        })
    }, 180)
    return () => {
      clearTimeout(timer)
      controller.abort()
    }
  }, [query, work, failure])

  async function submit(next = value) {
    if (pending.current || work.signal.aborted) return
    pending.current = true
    setBusy(true)
    try {
      const result = await work.save({ value: next.trim(), remove, files, review: plan?.review || options.summary })
      if (!work.signal.aborted) finish(result)
    } catch (err) {
      // handled-error-expected: show the owner API rejection without retrying a write.
      if (!work.signal.aborted) setError(errorMessage(err, failure))
    } finally {
      pending.current = false
      setBusy(false)
    }
  }
  const display = (name: string) => {
    if (command === "priority") return t("priority_" + name)
    if (command === "stack") return t("collaboration." + name)
    if (command === "provider" && name === "default") return t("routing_scope_user_default_provider")
    return name
  }
  const choice = choices?.find(([id]) => String(id) === value)
  const hint = hints[command]
  const picking = choices && !review && command !== "removeEpic"
  const waiting = (reversal && !plan) || (command === "answer" && !questions)
  const canSubmit = !readOnly && !waiting && command !== "answer" && !picking && !error
  const disabled = busy || (text && command !== "discussion" && !value.trim()) || (command === "attach" && !files.length)
  return (
    <Modal
      open
      label={label}
      onClose={back}
      backdropClassName="fixed inset-0 z-[100] flex items-start justify-center bg-black/50 px-3 pt-[7vh] backdrop-blur-sm"
      className="flex max-h-[86dvh] w-full max-w-[680px] flex-col overflow-hidden rounded-2xl bg-surface shadow-xl"
    >
      <header className="flex items-center gap-3 border-b border-border px-5 py-4">
        <span aria-hidden className="font-bold text-brand">
          &gt;
        </span>
        <h2 className="font-medium">{label}</h2>
        <span className="ml-auto truncate text-xs text-text-secondary" title={options.title}>
          {options.slug}
        </span>
      </header>
      <div className={`min-h-0 space-y-3 overflow-y-auto p-4 text-sm text-text-primary ${picking ? "sm:h-[min(55vh,420px)]" : ""}`}>
        <p className="break-words text-text-secondary">{options.title}</p>
        {picking && <p className="text-xs font-semibold uppercase tracking-wide text-text-secondary">{t("collaboration.options")}</p>}
        {error && (
          <p role="alert" className="text-danger">
            {error}
          </p>
        )}
        {waiting && !error && <p role="status">{t("loading")}</p>}
        {options.summary && <p className="break-words">{options.summary}</p>}
        {plan && <Reversal plan={plan} />}
        {questions &&
          (questions.length ? (
            <AgentQuestions
              questions={questions}
              onNotice={() => {}}
              onAnswered={async (question, answers) => {
                const result = await postJson<{ message: string }>(
                  "/api/v1/app/agent_questions/" + question.id + "/answer" + work.guard,
                  { answers },
                  work.signal
                )
                if (!work.signal.aborted) finish({ status: "completed", message: result.message, invalidate: ["jobs", "agentQuestions"] })
                return result
              }}
            />
          ) : (
            <p>{t("collaboration.empty")}</p>
          ))}
        {text && (
          <textarea
            aria-label={label}
            className={field}
            rows={command === "addTag" ? 1 : 5}
            maxLength={command === "addTag" ? 80 : 8000}
            value={value}
            onChange={(event) => setValue(event.target.value)}
            disabled={busy}
          />
        )}
        {command === "attach" && (
          <Input type="file" multiple aria-label={label} disabled={busy} onChange={(event) => setFiles(Array.from(event.target.files || []))} />
        )}
        {options.removals && !review && (
          <Select className={field} aria-label={t("collaboration.removeDependency")} value={remove} onChange={(e) => setRemove(e.target.value)}>
            <option disabled value="">
              {t("collaboration.removeDependency")}
            </option>
            {options.removals.map(([id, name]) => (
              <option key={id} value={id}>
                {name}
              </option>
            ))}
          </Select>
        )}
        {picking && searchable.includes(command) && (
          <Input
            type="search"
            className={field}
            aria-label={t("collaboration.search")}
            placeholder={t("collaboration.search")}
            value={query}
            maxLength={256}
            disabled={busy}
            onChange={(event) => {
              setQuery(event.target.value)
              setChoices(event.target.value ? [] : options.choices)
              setValue("")
            }}
          />
        )}
        {picking && !choices.length && <p role="status">{t("collaboration.empty")}</p>}
        {picking && (
          <div
            className="space-y-1"
            onKeyDown={(event) => {
              if (!["ArrowDown", "ArrowUp"].includes(event.key)) return
              event.preventDefault()
              const buttons = Array.from(event.currentTarget.querySelectorAll<HTMLButtonElement>("button:enabled"))
              buttons[(buttons.indexOf(event.target as HTMLButtonElement) + (event.key === "ArrowDown" ? 1 : -1) + buttons.length) % buttons.length]?.focus()
            }}
          >
            {choices.map(([id, name]) => (
              <Button
                variant="secondary"
                type="button"
                key={id}
                className="min-h-12 w-full gap-3 py-3 text-left focus:bg-brand/10 focus:text-brand"
                disabled={busy || !!error || String(options.current) === String(id) || (!!options.removals && !remove)}
                onClick={() => {
                  setValue(String(id))
                  if (flow === "form-confirmation" || (command === "priority" && id === "urgent")) setReview(true)
                  else void submit(String(id))
                }}
              >
                {command === "priority" && (
                  <span className="rounded-md bg-warning/10 p-2 text-warning">
                    <svg className="size-4" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.5" aria-hidden>
                      <path d="M4 18V3c5-4 7 4 12 0v8c-5 4-7-4-12 0" />
                    </svg>
                  </span>
                )}
                <span className="min-w-0 flex-1 break-words">{display(name)}</span>
                {String(options.current) === String(id) && <span className="text-xs">{t("collaboration.current")}</span>}
              </Button>
            ))}
          </div>
        )}
        {!picking && choice && (
          <p className="font-medium">
            {options.removals?.find(([id]) => String(id) === remove)?.[1]} {remove && "→ "} {display(choice[1])}
          </p>
        )}
        {!picking && hint && <p>{t("collaboration." + hint)}</p>}
        {review && command === "priority" && (
          <p>
            {t("priority_urgent_confirm_body_1")} {t("priority_urgent_confirm_body_2")}
          </p>
        )}
      </div>
      <footer className="flex flex-wrap justify-end gap-2 border-t border-border bg-surface-subtle px-4 py-3">
        {picking && (
          <div className="mr-auto hidden items-center gap-2 text-xs text-text-secondary sm:flex">
            <kbd>↑ ↓</kbd>
            {t("collaboration.navigate")}
            <kbd>↵</kbd>
            {t("collaboration.select")}
            <kbd>{"Esc"}</kbd>
            {t("collaboration.back")}
          </div>
        )}
        <Button variant="secondary" disabled={busy} onClick={() => (readOnly && !waiting && !error ? finish({ status: "completed" }) : back())}>
          {review ? t("collaboration.back") : readOnly ? t("collaboration.done") : t("cancel")}
        </Button>
        {canSubmit && (
          <Button disabled={disabled} variant={reversal || command === "detach" ? "danger" : "primary"} onClick={() => void submit()}>
            {command === "move" ? t("collaboration.send") : label}
          </Button>
        )}
      </footer>
    </Modal>
  )
}
