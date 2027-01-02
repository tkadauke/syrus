import { useEffect, useState } from "react"
import { createRoot } from "react-dom/client"
import { fetchChatShareCandidates, fetchChatShares, fetchInvitableUsers } from "../../api/chats"
import { postJson } from "../../api/client"
import { Checkbox } from "../../components/Checkbox"
import { Button } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { Textarea } from "../../components/Textarea"
import { Input } from "../../components/Input"
import { Select } from "../../components/Select"
import { useT } from "../../hooks/useT"
import type { Invocation } from "../../actions/types"
import { chatWorkspace } from "./actionContext"

type Values = Record<string, string | string[]>
type Choice = [string, string]
type Form = { keyName: string; label: string; request: Invocation; review: boolean }
const pickers: Record<string, string> = {
  share: "recipient",
  revoke: "id",
  participants: "user_id",
  remove: "user_id",
  attach: "repository_id",
  detach: "repository_id",
  cancel_wakeup: "wakeup_id",
  switch_provider: "provider"
}

async function options({ keyName, request }: Form, query: string, warning: string): Promise<Choice[]> {
  const [target] = request.targets
  const { id, revision } = target
  if (keyName === "share") {
    const { targets } = await fetchChatShareCandidates(id, query)
    return targets.map((person) => [
      JSON.stringify([person.target_type, person.target_id]),
      [person.name, person.handle, person.repository_access_warning && warning].filter(Boolean).join(" · ")
    ])
  }
  if (keyName === "revoke")
    return (await fetchChatShares(id)).shares.map((person) => [String(person.id), [person.name, person.handle].filter(Boolean).join(" · ")])
  if (keyName === "participants") return (await fetchInvitableUsers(id, query)).map((user) => [String(user.id), user.name])
  if (keyName === "remove") {
    const chat = chatWorkspace(target)?.payload.chat
    return (chat?.participants ?? [])
      .filter((p) => p.role !== "owner" && (chat?.user_id === request.context.account || p.id === request.context.account))
      .map((p) => [String(p.id), p.name])
  }
  const data = await postJson<Record<string, Choice[]>>(
    `/api/v1/app/chats/${id}/actions/options`,
    { revision, account: request.context.account, query },
    request.signal
  )
  return data[keyName].map(([value, name]) => [String(value), name])
}

export function ChatActionForm({ form, finish }: { form: Form; finish(values?: Values): void }) {
  const { keyName: key, label, request, review } = form
  const { t } = useT("chat")
  const [target] = request.targets
  const payload = chatWorkspace(target)?.payload
  const [query, setQuery] = useState("")
  const [choices, setChoices] = useState<Choice[]>()
  const [failed, setFailed] = useState(false)
  const [pending, setPending] = useState<Values>()
  const [selected, setSelected] = useState<number[]>([])
  const picker = pickers[key]
  const goal = payload?.active_goal ?? payload?.chat.active_goal
  const messages = payload?.messages.filter((m) => ["user", "assistant"].includes(m.role) && m.text?.trim()) ?? []
  useEffect(() => {
    if (!picker) return
    let live = true
    setChoices(undefined)
    setFailed(false)
    void options(form, query, t("share_repository_warning")).then(
      (items) => {
        if (live) setChoices(items)
      },
      () => {
        if (live) setFailed(true)
      }
    )
    return () => {
      live = false
    }
  }, [form, picker, query, t])

  const close = () => (pending ? setPending(undefined) : finish())
  const coding = ["submit", "create_coding_handoff"].includes(key)
  const title = ["proposal", "submit", "fork", "branch"].includes(key)
  const prompt = ["summarize", "schedule", "start_loop", "edit_goal"].includes(key)
  return (
    <Modal
      open
      label={label}
      onClose={close}
      className="max-h-[90dvh] w-full max-w-2xl overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-6 text-text-primary shadow-xl"
    >
      <h2 className="text-xl font-semibold">{label}</h2>
      <p className="my-3 break-words text-sm text-text-secondary">
        CHAT-{target.id} · {payload?.chat.title}
      </p>
      {key === "share" && <p>{t("share_dialog_description")}</p>}
      {key === "proposal" && (
        <p>
          {payload?.chat.repository?.slug} · {t("actions.proposal_hint")}
        </p>
      )}
      {coding && (
        <p className="break-words">
          {payload?.attached_coding_job?.slug} {payload?.chat.repository?.slug} · {payload?.chat.coding_checkout_branch} · {t("actions.coding_hint")}
        </p>
      )}
      <form
        className="mt-4 space-y-4"
        onSubmit={(event) => {
          event.preventDefault()
          if (pending) return finish(pending)
          const fields = new FormData(event.currentTarget)
          const values: Values = Object.fromEntries([...fields].map(([k, v]) => [k, String(v).trim()]))
          if (key === "fork") values.message_ids = fields.getAll("message_ids").map(String)
          if (review) setPending(values)
          else finish(values)
        }}
      >
        <div hidden={!!pending} className="space-y-4">
          {key === "create_coding_handoff" && (
            <label className="block">
              {label}
              <Select required name="job_id" defaultValue="">
                <option disabled value="">
                  {t("actions.choose")}
                </option>
                <option value={payload?.attached_coding_job?.id}>
                  {payload?.attached_coding_job?.slug} · {payload?.attached_coding_job?.title}
                </option>
              </Select>
            </label>
          )}
          {key === "rename" && (
            <label className="block">
              {t("actions.new_title")}
              <Input required name="name" defaultValue={payload?.chat.title ?? ""} />
            </label>
          )}
          {title && (
            <label className="block">
              {t("actions.new_title")}
              <Input required name="title" defaultValue={key === "submit" ? "" : (payload?.chat.title ?? "")} />
            </label>
          )}
          {["proposal", "submit"].includes(key) && (
            <label className="block">
              {t("description")}
              <Textarea
                rows={6}
                required
                name="description"
                defaultValue={
                  key === "proposal"
                    ? messages
                        .slice(-4)
                        .map((m) => m.text)
                        .join("\n\n")
                    : ""
                }
              />
            </label>
          )}
          {key === "fork" && (
            <fieldset className="min-w-0">
              <legend className="mb-2">
                {t("actions.context")} · {selected.length}/40
              </legend>
              <div className="max-h-[42dvh] divide-y divide-border overflow-y-auto rounded border border-border">
                {messages.map((m) => {
                  const checked = selected.includes(m.id)
                  return (
                    <label key={m.id} className="flex items-start gap-3 p-3 text-sm hover:bg-surface-raised has-checked:bg-brand/10">
                      <Checkbox
                        className="mt-0.5"
                        name="message_ids"
                        value={m.id}
                        checked={checked}
                        disabled={!checked && selected.length >= 40}
                        onChange={() => setSelected(checked ? selected.filter((id) => id !== m.id) : [...selected, m.id])}
                      />
                      <span className="min-w-0 whitespace-pre-wrap [overflow-wrap:anywhere]">
                        <span className="text-text-secondary">#{m.id} · </span>
                        {m.text}
                      </span>
                    </label>
                  )
                })}
                {!messages.length && (
                  <p className="p-3" role="status">
                    {t("actions.empty")}
                  </p>
                )}
              </div>
            </fieldset>
          )}
          {prompt && (
            <label className="block">
              {t(key === "edit_goal" ? "goal_prompt_label" : key === "summarize" ? "actions.focus" : "actions.prompt")}
              <Textarea required name="prompt" defaultValue={key === "edit_goal" ? goal?.prompt : ""} />
            </label>
          )}
          {key === "edit_goal" && (
            <label className="block">
              {t("goal_completion_label")}
              <Textarea name="completion_condition" defaultValue={goal?.completion_condition ?? ""} />
            </label>
          )}
          {key === "schedule" && (
            <label className="block">
              {t("actions.time")}
              <Input type="datetime-local" name="fire_at" required />
            </label>
          )}
          {key === "start_loop" && (
            <label className="block">
              {t("actions.interval")}
              <Input type="number" min={60} name="interval_seconds" />
            </label>
          )}
          {["share", "participants", "attach"].includes(key) && (
            <Input aria-label={t("actions.search")} placeholder={t("actions.search")} value={query} onChange={(event) => setQuery(event.target.value)} />
          )}
          {picker && (
            <label className="block">
              {label}
              <Select required name={picker} key={query} defaultValue="">
                <option value="" disabled>
                  {t("actions.choose")}
                </option>
                {choices?.map(([value, name]) => (
                  <option key={value} value={value}>
                    {name}
                  </option>
                ))}
              </Select>
            </label>
          )}
          {failed && <p role="alert">{t("actions.failed")}</p>}
          {choices?.length === 0 && <p role="status">{t("actions.empty")}</p>}
        </div>
        {pending && key === "start_loop" && (
          <dl className="space-y-4">
            <div>
              <dt className="text-sm text-text-secondary">{t("actions.prompt")}</dt>
              <dd className="whitespace-pre-wrap [overflow-wrap:anywhere]">{pending.prompt}</dd>
            </div>
            <div>
              <dt className="text-sm text-text-secondary">{t("actions.repeat")}</dt>
              <dd className="font-semibold">
                {pending.interval_seconds ? t("actions.every_seconds", { seconds: pending.interval_seconds }) : t("actions.after_each_turn")}
              </dd>
            </div>
          </dl>
        )}
        {pending && key !== "start_loop" && (
          <div className="whitespace-pre-wrap break-words">
            {Object.entries(pending).map(([field, value]) => (
              <p key={field}>{choices?.find(([id]) => field === picker && id === value)?.[1] ?? value}</p>
            ))}
          </div>
        )}
        <div className="flex justify-end gap-2">
          <Button variant="secondary" type="button" onClick={close}>
            {t("back")}
          </Button>
          <Button type="submit" disabled={(!!picker && !choices?.length) || (key === "fork" && !selected.length)}>
            {t(pending ? "confirm" : review ? "actions.review" : "save")}
          </Button>
        </div>
      </form>
    </Modal>
  )
}

export function collectChatInput(form: Form) {
  return new Promise<Values | undefined>((resolve) => {
    const root = createRoot(document.createElement("div"))
    const signal = form.request.signal
    function cancel() {
      finish()
    }
    function finish(values?: Values) {
      signal.removeEventListener("abort", cancel)
      queueMicrotask(() => root.unmount())
      resolve(values)
    }
    if (signal.aborted) return cancel()
    signal.addEventListener("abort", cancel, { once: true })
    root.render(<ChatActionForm form={form} finish={finish} />)
  })
}
