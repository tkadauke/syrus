import { Input } from "../../components/Input"
import { Select } from "../../components/Select"
import { Checkbox } from "../../components/Checkbox"
import { useLayoutEffect, useState, type FormEvent } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { useActionContext, useActionPublisher } from "../../actions/ActionScope"
import { deleteJson, patchJson, postJson } from "../../api/client"
import { confirmChatProposalBatch, type ChatRecord, type ChatPendingAction, type ChatPendingActionGroup, type ChatProposal } from "../../api/chats"
import { Button } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { useT } from "../../hooks/useT"
import { ProposalCard, ProposalEditModal, PendingActionCard, PendingActionGroupCard } from "./ProposalCards"
import { mountReview, type ReviewRequest } from "./proposalActionHost"
import type { ChatQueryKey } from "./constants"

type Props = { chat: ChatRecord; prefix: string; queryKey: ChatQueryKey; onNotice(message: string | null): void }
type Review = {
  review: string
  proposal?: ChatProposal
  pending?: ChatPendingAction
  group?: ChatPendingActionGroup
  proposals?: (Pick<ChatProposal, "id" | "title" | "body" | "slug"> & { children: { title: string; body: string }[] })[]
  content?: string
  about?: string
  repositories?: { id: number; slug: string }[]
}

export function ProposalActions(props: Props) {
  const { chat } = props
  const scope = useActionContext()
  const id = String(chat.id)
  const revision = String(chat.entity_revision ?? 0)
  useActionPublisher({ current: { type: "chat", id, revision } })
  const [request, setRequest] = useState<ReviewRequest>()
  useLayoutEffect(() => {
    setRequest(undefined)
    if (scope) return mountReview(id, setRequest)
  }, [scope, id, revision])
  return request ? <ReviewDialog key={JSON.stringify(request)} {...props} request={request} close={() => setRequest(undefined)} /> : null
}

const field = "mt-1 w-full rounded border border-border bg-surface px-3 py-2 text-sm text-text-primary"
function DraftFields({ suffix = "", placement = false }: { suffix?: string; placement?: boolean }) {
  const { t } = useT("chat")
  return (
    <>
      <label>
        {t("proposal_actions.title")}
        <Input required className="mt-1" name={"title" + suffix} />
      </label>
      <label>
        {t("proposal_actions.body")}
        <textarea required className={field} rows={4} name={"body" + suffix} />
      </label>
      {placement && (
        <label>
          {t("proposal_actions.platform")}
          <Select className="mt-1" name={"os" + suffix} required defaultValue="">
            <option value="" disabled>
              {t("proposal_actions.choose")}
            </option>
            <option value="linux">{t("proposal_actions.linux")}</option>
            <option value="macos">{t("proposal_actions.macos")}</option>
          </Select>
        </label>
      )}
    </>
  )
}

function ReviewDialog({ request, chat, close, onNotice, queryKey, prefix }: Props & { request: ReviewRequest; close(): void }) {
  const { t } = useT("chat")
  const client = useQueryClient()
  const [review, setReview] = useState<Review>()
  const [error, setError] = useState(false)
  const [selected, setSelected] = useState<number[]>([])
  const [children, setChildren] = useState(1)
  const base = "/api/v1/app/chats/" + chat.id
  const key = request.command
  const title = t("proposal_actions." + key)
  useLayoutEffect(() => {
    const controller = new AbortController()
    postJson<Review>(base + "/action_review", request, controller.signal).then(
      (data) => {
        if (!controller.signal.aborted) setReview(data)
      },
      () => {
        if (!controller.signal.aborted) setError(true)
      }
    )
    return () => controller.abort()
  }, [base, request])

  function done(message: string | null) {
    void client.invalidateQueries({ queryKey: ["chats", String(chat.id)] })
    onNotice(message || t("proposal_actions.saved"))
    close()
  }

  const submit = useMutation({
    mutationFn: async (form: FormData) => {
      if (!review) throw new Error("Missing action review")
      const token = review.review
      const search = "?action_review=" + encodeURIComponent(token)
      const { pending, group } = review
      if (review.proposals) {
        const results = await confirmChatProposalBatch(chat.id, form.getAll("proposal").map(Number), form.has("backlog"), token)
        if (results.some((row) => row.error)) return t("proposal_actions.partial")
      } else if (group) {
        if (key === "delete_group") await deleteJson(group.app_dismiss_path + search)
        else await postJson((key === "confirm_group" ? group.app_confirm_path : group.app_reject_path) + search)
      } else if (pending && key !== "withdraw") {
        if (key === "edit_pending") await patchJson(base + "/pending_actions/" + pending.id + search, { about: form.get("about") })
        else if (key === "delete_pending") await deleteJson(pending.app_cancel_path + search)
        else await postJson(pending.app_confirm_path + search)
      } else {
        const draft = (suffix: string) => ({ title: form.get("title" + suffix), body: form.get("body" + suffix), os: form.get("os" + suffix) })
        const result = await postJson<{ awaiting_approval: boolean }>(base + "/automation", {
          action_review: token,
          content: form.get("content"),
          repository_id: Number(form.get("repository")),
          ...draft(""),
          jobs: key === "propose_bundle" ? Array.from({ length: children }, (_, i) => draft(String(i))) : undefined
        })
        if (result.awaiting_approval) return t("proposal_actions.approval")
      }
      return t("proposal_actions.saved")
    },
    onSuccess: done
  })
  function send(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    if (review?.proposals && !data.has("proposal")) return
    submit.mutate(data)
  }
  if (review?.proposal && key === "edit_proposal") {
    return (
      <ProposalEditModal
        chatId={chat.id}
        proposal={{ ...review.proposal, app_update_path: base + "/proposals/" + review.proposal.id }}
        queryKey={queryKey}
        search={"?action_review=" + encodeURIComponent(review.review)}
        onClose={close}
        onNotice={done}
      />
    )
  }

  return (
    <Modal
      open
      label={title}
      onClose={() => {
        if (!submit.isPending) close()
      }}
      className="max-h-[88dvh] w-full max-w-[680px] overflow-y-auto rounded-xl bg-surface text-sm text-text-primary shadow-xl"
    >
      <header className="flex items-center gap-3 border-b border-border px-5 py-4">
        <span aria-hidden className="text-lg font-bold text-brand">
          &gt;
        </span>
        <h2 className="font-semibold">{title}</h2>
        <span className="ml-auto max-w-[45%] truncate text-xs text-text-secondary">{chat.title}</span>
      </header>
      <div className="space-y-4 p-5">
        {error || submit.isError ? (
          <p role="alert" className="text-danger-text">
            {t("proposal_actions.failed")}
          </p>
        ) : null}
        {!review && !error && <p role="status">{t("proposal_actions.loading")}</p>}
        {review && key === "delete_group" && <p>{t("proposal_actions.dismiss_hint")}</p>}
        {review && (key === "delete_pending" || key === "withdraw") && <p>{t("proposal_actions.withdraw_hint")}</p>}
        {review && key === "confirm_group" && <p>{t("proposal_actions.group_hint")}</p>}
        {review?.proposal && (
          <ProposalCard
            proposal={review.proposal}
            queryKey={queryKey}
            prefix={prefix}
            onNotice={done}
            review={{ token: review.review, reject: key === "reject_proposal" }}
          />
        )}
        {review?.pending && <PendingActionCard preview pendingAction={review.pending} queryKey={queryKey} onNotice={done} />}
        {review?.group && <PendingActionGroupCard preview pendingActionGroup={review.group} queryKey={queryKey} onNotice={done} />}
        <form onSubmit={send} className="flex flex-col gap-4">
          {review?.repositories && (
            <>
              <p>{t(key === "coding_job" ? "proposal_actions.coding_hint" : "proposal_actions.draft_hint")}</p>
              <label>
                {t("proposal_actions.repository")}
                <Select className="mt-1" name="repository" required defaultValue="">
                  <option value="" disabled>
                    {t("proposal_actions.choose")}
                  </option>
                  {review.repositories.map((repo) => (
                    <option key={repo.id} value={repo.id}>
                      {repo.slug}
                    </option>
                  ))}
                </Select>
              </label>
              <DraftFields placement={key === "propose_job"} />
              {key === "propose_bundle" && (
                <>
                  {Array.from({ length: children }, (_, i) => (
                    <fieldset key={i} className="flex flex-col gap-3 rounded border border-border p-3">
                      <legend>{t("proposal_actions.child", { number: i + 1 })}</legend>
                      <DraftFields suffix={String(i)} placement />
                    </fieldset>
                  ))}
                  <div className="flex gap-2">
                    <Button type="button" variant="secondary" disabled={children >= 40} onClick={() => setChildren(children + 1)}>
                      {t("proposal_actions.add")}
                    </Button>
                    {children > 1 && (
                      <Button type="button" variant="secondary" onClick={() => setChildren(children - 1)}>
                        {t("proposal_actions.remove")}
                      </Button>
                    )}
                  </div>
                </>
              )}
            </>
          )}
          {review && key === "update_context" && (
            <label>
              {t("proposal_actions.context")}
              <textarea className={field} rows={6} name="content" required defaultValue={review.content} />
            </label>
          )}
          {review && key === "remove_context" && (
            <>
              <p>{t("proposal_actions.remove_hint")}</p>
              <pre className="whitespace-pre-wrap break-words">{review.content}</pre>
            </>
          )}
          {review && key === "edit_pending" && (
            <label>
              {t("proposal_actions.about")}
              <textarea className={field} rows={5} name="about" defaultValue={review.about} />
            </label>
          )}
          {review?.proposals && (
            <>
              <p>{t("proposal_actions.batch_hint")}</p>
              {review.proposals.map((card) => (
                <div key={card.id}>
                  <label>
                    <Checkbox
                      name="proposal"
                      value={card.id}
                      checked={selected.includes(card.id)}
                      onChange={(event) => setSelected(event.target.checked ? [...selected, card.id] : selected.filter((id) => id !== card.id))}
                    />{" "}
                    {card.slug} · {card.title}
                  </label>
                  <p className="whitespace-pre-wrap break-words text-text-secondary">{card.body}</p>
                  {card.children.map((child, index) => (
                    <details className="ml-6" key={index}>
                      <summary>{child.title}</summary>
                      <p className="whitespace-pre-wrap break-words text-text-secondary">{child.body}</p>
                    </details>
                  ))}
                </div>
              ))}
              <label>
                <Checkbox name="backlog" /> {t("proposal_actions.backlog")}
              </label>
            </>
          )}
          <div className="flex flex-wrap justify-end gap-2">
            <Button type="button" variant="secondary" disabled={submit.isPending} onClick={close}>
              {t("cancel")}
            </Button>
            {review && !review.proposal && (
              <Button type="submit" disabled={submit.isPending || submit.isError || (key === "create_batch" && selected.length === 0)}>
                {key === "create_batch" ? t("proposal_actions.batch_submit") : title}
              </Button>
            )}
          </div>
        </form>
      </div>
    </Modal>
  )
}
