import { useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card } from "@app/components/Card"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { useT } from "@app/hooks/useT"

type Item = {
  id: number | null
  link_id: number | null
  job_id?: number
  owner_user_id: number | null
  due_on: string | null
  status: string
  rationale: string | null
  overdue: boolean
  decision_needed: boolean
  needs_attachment?: boolean
}

export type PreventionPage = { follow_ups: Item[]; owners: [number, string][]; responding: boolean }

function AttachFiledJob({ item, endpoint }: { item: Item; endpoint: string }) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const attach = useMutation({
    mutationFn: () => postJson(endpoint + "/disposition", { disposition: "attach", follow_up_id: item.id }),
    onSuccess: () => client.invalidateQueries({ queryKey: ["incidents"] })
  })
  return (
    <>
      <Button disabled={attach.isPending} onClick={() => attach.mutate()}>
        {t("prevention.attach")}
      </Button>
      {attach.isError && <p role="alert">{t("workError")}</p>}
    </>
  )
}

function Decision({ item, owners, endpoint }: { item?: Item; owners: PreventionPage["owners"]; endpoint: string }) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const [choice, choose] = useState(item ? "track" : "no_action")
  const save = useMutation({
    mutationFn: (fields: FormData) =>
      postJson(endpoint + "/disposition", {
        link_id: item?.link_id ?? undefined,
        follow_up_id: item && !item.link_id ? item.id : undefined,
        replacement_job_id: fields.has("replacement") ? Number(fields.get("replacement")) : undefined,
        disposition: choice,
        ...(choice === "track" ? { owner_user_id: Number(fields.get("owner")), due_on: fields.get("due") } : { rationale: fields.get("reason") })
      }),
    onSuccess: () => client.invalidateQueries({ queryKey: ["incidents"] })
  })
  return (
    <details onToggle={() => save.reset()}>
      <summary className="cursor-pointer text-sm text-brand">{t(item ? "prevention.edit" : "prevention.record")}</summary>
      <form
        className="mt-2 grid gap-3 sm:grid-cols-2"
        onSubmit={(event) => {
          event.preventDefault()
          const form = event.currentTarget
          save.mutate(new FormData(form), {
            onSuccess: () => {
              form.closest("details")?.removeAttribute("open")
              form.reset()
            }
          })
        }}
      >
        <label>
          {t("prevention.decision")}
          <Select value={choice} onChange={(event) => choose(event.target.value)}>
            {item && <option value="track">{t("prevention.track")}</option>}
            <option value="accepted_risk">{t("prevention.accept")}</option>
            <option value="no_action">{t("prevention.no_action")}</option>
          </Select>
        </label>
        {choice === "track" ? (
          <>
            {item?.decision_needed && (
              <label>
                {t("prevention.replacement")}
                <Input name="replacement" type="number" min={1} required />
              </label>
            )}
            <label>
              {t("prevention.owner")}
              <Select name="owner" required defaultValue={item?.owner_user_id ?? ""}>
                <option value="">{t("prevention.unassigned")}</option>
                {owners.map(([id, name]) => (
                  <option key={id} value={id}>
                    {name || t("human", { user: id })}
                  </option>
                ))}
              </Select>
            </label>
            <label>
              {t("prevention.due")}
              <Input name="due" type="date" defaultValue={item?.due_on ?? ""} required />
            </label>
          </>
        ) : (
          <label>
            {t("fields.rationale")}
            <Input required name="reason" maxLength={4000} />
          </label>
        )}
        <Button type="submit" className="self-end" disabled={save.isPending}>
          {t("prevention.save")}
        </Button>
        {save.isError && <p role="alert">{t("workError")}</p>}
      </form>
    </details>
  )
}

export function Prevention({ page, endpoint }: { page: PreventionPage; endpoint: string }) {
  const { t } = useT("incidents")
  const names = new Map(page.owners)
  return (
    <Card>
      <h3 className="font-semibold">{t("prevention.title")}</h3>
      <ul className="divide-y divide-border">
        {page.follow_ups.map((item) => (
          <li key={item.link_id ? "link" + item.link_id : item.id} className="space-y-1 py-3 [overflow-wrap:anywhere]">
            <p>
              {item.job_id && (
                <a className="text-brand hover:underline" href={"/jobs/" + item.job_id}>
                  JOB-{item.job_id} ·{" "}
                </a>
              )}
              <strong>{t("prevention." + item.status)}</strong>
              {item.overdue && <strong> · {t("prevention.overdue")}</strong>}
            </p>
            <p className="text-sm text-text-secondary">
              {item.owner_user_id ? names.get(item.owner_user_id) || t("human", { user: item.owner_user_id }) : t("prevention.unassigned")}
              {item.due_on && (
                <>
                  {" "}
                  · {t("prevention.due")} <time dateTime={item.due_on}>{item.due_on}</time>
                </>
              )}
            </p>
            {item.decision_needed && <p>{t("prevention.replace")}</p>}
            {item.rationale && <p>{item.rationale}</p>}
            {page.responding && item.needs_attachment && <AttachFiledJob item={item} endpoint={endpoint} />}
            {page.responding && !item.needs_attachment && (item.link_id || item.decision_needed) && (
              <Decision item={item} owners={page.owners} endpoint={endpoint} />
            )}
          </li>
        ))}
      </ul>
      {page.responding && <Decision owners={page.owners} endpoint={endpoint} />}
    </Card>
  )
}
