import { useActionPublisher } from "@app/pluginSdk"
import { Prevention, type PreventionPage } from "./Prevention"
import { StatusPill } from "@app/components/StatusPill"
import { useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link, useNavigate } from "react-router-dom"
import { getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Card, Skeleton } from "@app/components/Card"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { useT } from "@app/hooks/useT"

type Attribution = {
  relationship: string
  certainty?: string
  author: { actor_kind: string; user_id: number; coworker_id?: number }
  created_at: string
}
type Row = Attribution & {
  id: number
  target_type: string
  target_ref: string
  rationale?: string
  target: { title: string; path: string; state?: string; closure_reason?: string; recovered_at?: string }
}
type Page = PreventionPage & {
  links: Row[]
  incoming: (Attribution & { display_id: string; path: string; title: string })[]
  responding: boolean
  relations: Record<string, string[]>
}

function AttributionLine({ row, relationId }: { row: Attribution; relationId?: string }) {
  const { t } = useT("incidents")
  const author = row.author
  return (
    <p className="text-sm text-text-secondary">
      <span id={relationId}>{t("relations." + row.relationship)}</span> {row.certainty && <strong>· {t("relations." + row.certainty)}</strong>} ·{" "}
      {author.coworker_id ? t("coworker", { user: author.coworker_id }) : t(author.actor_kind === "human" ? "human" : "agentAuthor", { user: author.user_id })}
      {" · "}
      <time dateTime={row.created_at}>{new Date(row.created_at).toLocaleString()}</time>
    </p>
  )
}

function Incoming({ rows }: { rows: Page["incoming"] }) {
  return (
    <>
      {rows.map((row) => (
        <div key={row.display_id + row.relationship}>
          <Link className="text-brand hover:underline" to={row.path}>
            {row.display_id} · {row.title}
          </Link>
          <AttributionLine row={row} />
        </div>
      ))}
    </>
  )
}

function OtherIncidents({ endpoint, id }: { endpoint: string; id: number }) {
  const { t } = useT("incidents")
  const [open, setOpen] = useState(false)
  const { data, isError } = useQuery({
    queryKey: ["incidents", endpoint, id],
    queryFn: ({ signal }) => getJson<Pick<Page, "incoming">>(endpoint + "?link_id=" + id, { signal }),
    enabled: open,
    gcTime: 0,
    retry: false
  })
  return (
    <details onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary className="cursor-pointer text-sm">{t("otherIncidents")}</summary>
      {open && (isError ? t("unavailable") : !data ? <Skeleton className="h-8" /> : data.incoming.length ? <Incoming rows={data.incoming} /> : t("noLinks"))}
    </details>
  )
}

export type Source = { from: string; ref: string; relation?: string }

export function LinkSource({ source }: { source: Source }) {
  const { t } = useT("incidents")
  const navigate = useNavigate()
  const [reference, setReference] = useState("")
  return (
    <Card>
      <label>
        {t("destination")}
        <Input value={reference} onChange={(event) => setReference(event.target.value.trim())} />
      </label>
      {reference && (
        <Button onClick={() => navigate("/incidents/" + encodeURIComponent(reference) + "?" + new URLSearchParams({ ...source, work: "1" }) + "#timeline")}>
          {t("work")}
        </Button>
      )}
    </Card>
  )
}

export function Work({
  reference,
  planned,
  source,
  revision,
  mode,
  selected,
  close
}: {
  reference: string
  planned: boolean
  source?: Source
  revision?: string
  mode?: "link" | "unlink" | "followUp"
  selected?: string
  close?: () => void
}) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const endpoint = "/api/v1/app/incidents/" + reference + "/work"
  const { data, isError } = useQuery({
    queryKey: ["incidents", endpoint],
    queryFn: ({ signal }) => getJson<Page>(endpoint, { signal }),
    retry: false,
    gcTime: 0,
    refetchInterval: 30000
  })
  const [chosen, setChosen] = useState<number>()
  const focused = data?.responding && !isError && data.links.find((row) => row.id === chosen)
  useActionPublisher(revision && focused ? { focus: { type: "incidentLink", id: String(focused.id), revision } } : {})
  const [type, setType] = useState(source?.from ?? "job")
  const [relation, setRelation] = useState(source?.from === "failure" ? "detected" : "evidence")
  const change = useMutation({
    mutationFn: (input: Record<string, unknown>) => postJson(endpoint + ("link_id" in input ? "/unlink" : ""), input),
    onSuccess: async () => {
      close?.()
      await Promise.all(["incidents", "pluginBacklinks"].map((key) => client.invalidateQueries({ queryKey: [key] })))
    }
  })
  if (isError) return <p role="alert">{t("unavailable")}</p>
  if (!data) return <Skeleton className="h-16" />
  if (!data.relations[type]) return <p role="alert">{t("unavailable")}</p>
  if (mode === "followUp") return <Prevention page={data} endpoint={endpoint} />
  if (mode === "unlink" && !data.links.some((row) => String(row.id) === selected)) return <p role="alert">{t("unavailable")}</p>
  const prefix = mode ? "action-" : ""
  const cause = ["primary", "introduced"].includes(relation)
  const hint = ["url", "log"].includes(type) ? "urlRef" : ["pr", "commit", "component", "path"].includes(type) ? "codeRef" : "numericRef"
  const recurrence = planned ? "occurred_during" : "recurred_from"
  return (
    <div className="space-y-3">
      {!mode && (
        <Link className="text-brand hover:underline" to={`/incidents?from=incident&ref=${reference.slice(4)}&relation=${recurrence}`}>
          {t(planned ? "fileImpact" : "fileRecurrence")}
        </Link>
      )}
      {mode !== "unlink" && data.responding && (
        <Card>
          <form
            className="space-y-3"
            onSubmit={(event) => {
              event.preventDefault()
              const fields = new FormData(event.currentTarget)
              change.mutate({ ...Object.fromEntries(fields), show_recovery: fields.has("show_recovery") })
            }}
          >
            <div className="grid gap-3 sm:grid-cols-2">
              <label>
                {t("resource")}
                <Select
                  name="target_type"
                  value={type}
                  onChange={(event) => {
                    setType(event.target.value)
                    setRelation("evidence")
                  }}
                >
                  {Object.keys(data.relations).map((key) => (
                    <option key={key} value={key}>
                      {t("resources." + key)}
                    </option>
                  ))}
                </Select>
              </label>
              <label>
                {t(hint)}
                <Input key={type} name="target_ref" defaultValue={type === source?.from ? source.ref : ""} required maxLength={2048} />
              </label>
              <label>
                {t("relationship")}
                <Select name="relationship" value={relation} onChange={(event) => setRelation(event.target.value)}>
                  {data.relations[type].map((key) => (
                    <option key={key} value={key}>
                      {t("relations." + key)}
                    </option>
                  ))}
                </Select>
              </label>
              {cause && (
                <label>
                  {t("certainty")}
                  <Select name="certainty">
                    {["suspected", "confirmed"].map((key) => (
                      <option key={key} value={key}>
                        {t("relations." + key)}
                      </option>
                    ))}
                  </Select>
                </label>
              )}
              {type === "failure" && <Checkbox name="show_recovery" label={t("showRecovery")} />}
              <label>
                {t("fields.rationale")}
                <Input name="rationale" maxLength={4000} />
              </label>
            </div>
            <Button type="submit" disabled={change.isPending}>
              {t("addLink")}
            </Button>
          </form>
        </Card>
      )}
      {!mode && data.follow_ups && <Prevention page={data} endpoint={endpoint} />}
      {change.isError && <p role="alert">{t("workError")}</p>}
      {!data.links.length && !data.incoming.length && <p>{t("noLinks")}</p>}
      {mode !== "link" && (
        <ul className="divide-y divide-border">
          {data.links
            .filter((row) => !mode || String(row.id) === selected)
            .map((row) => (
              <li key={row.id} className="space-y-1 py-3 [overflow-wrap:anywhere]">
                {!mode && revision && data.responding && (
                  <Checkbox
                    label={t("commands.selectLink")}
                    aria-describedby={`work-target-${row.id} work-relation-${row.id}`}
                    checked={chosen === row.id}
                    onChange={(event) => setChosen(event.target.checked ? row.id : undefined)}
                  />
                )}
                <AttributionLine row={row} relationId={`${prefix}work-relation-${row.id}`} />
                <a id={`${prefix}work-target-${row.id}`} className="text-brand hover:underline" href={row.target.path} rel="noreferrer">
                  {t("resources." + row.target_type)} · {row.target.title}
                </a>
                {row.target.state && <StatusPill state={row.target.state} />}
                {row.target.closure_reason && <span> · {row.target.closure_reason}</span>}
                {row.target.recovered_at && (
                  <p>
                    {t("recovered")} · {new Date(row.target.recovered_at).toLocaleString()}
                  </p>
                )}
                {row.rationale && <p>{row.rationale}</p>}
                <OtherIncidents endpoint={endpoint} id={row.id} />
                {data.responding && (
                  <div>
                    <Button
                      variant="secondary"
                      aria-labelledby={`${prefix}unlink-${row.id} ${prefix}work-target-${row.id} ${prefix}work-relation-${row.id}`}
                      disabled={change.isPending}
                      onClick={() => change.mutate({ link_id: row.id })}
                    >
                      <span id={`${prefix}unlink-${row.id}`}>{t("unlink")}</span>
                    </Button>
                  </div>
                )}
              </li>
            ))}
        </ul>
      )}
      {!mode && !!data.incoming.length && <h3 className="font-semibold">{t("incoming")}</h3>}
      {!mode && <Incoming rows={data.incoming} />}
    </div>
  )
}
