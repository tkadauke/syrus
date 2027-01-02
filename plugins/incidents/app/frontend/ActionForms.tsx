import { useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { ApiError, getJson, postForm, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { Textarea } from "@app/components/Textarea"
import { useT } from "@app/hooks/useT"
import { FilePreview, useAttachment, type Attachment } from "./Media"

type Related = { display_id: string; title: string; state: string; web_path: string; snippet?: string; signed_lesson?: string }
export function RelatedReports() {
  const { t } = useT("incidents")
  const search = useMutation({
    mutationFn: (query: string) => postJson<{ incidents: Related[] }>("/api/v1/app/incident_actions/related", { query }),
    gcTime: 0
  })
  return (
    <form
      className="space-y-3"
      onSubmit={(event) => {
        event.preventDefault()
        search.mutate(String(new FormData(event.currentTarget).get("query")).trim())
      }}
    >
      <label className="block">
        {t("fields.symptoms")}
        <Input name="query" required pattern=".*\S.*" maxLength={256} />
      </label>
      <Button type="submit" disabled={search.isPending}>
        {t("commands.related")}
      </Button>
      {search.isError && <p role="alert">{t("unavailable")}</p>}
      {search.data?.incidents.length === 0 && <p>{t("empty")}</p>}
      {search.data?.incidents.map((row) => (
        <div className="border-t border-border pt-3" key={row.display_id}>
          <Link className="font-medium text-brand" to={row.web_path}>
            {row.display_id} · {row.title}
          </Link>{" "}
          · {t(row.state)}
          <p>{row.snippet}</p>
          {row.signed_lesson && (
            <p>
              {t("related.signed_lesson")} · {row.signed_lesson}
            </p>
          )}
        </div>
      ))}
    </form>
  )
}

type Props = { reference: string; close: () => void }
export function Attach({ reference, close }: Props) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const path = "/api/v1/app/incident_decisions/"
  const [text, setText] = useState("")
  const preview = useMutation({
    gcTime: 0,
    mutationFn: (evidence: string) =>
      postJson<{ revision: string; readers: number; display_id: string; title: string }>(path + "preview_attachment", { incident_id: reference, evidence })
  })
  const [key] = useState(() => crypto.randomUUID())
  const save = useMutation({
    mutationFn: () =>
      postJson(path + "attach", { incident_id: reference, evidence: preview.variables, revision: preview.data?.revision, idempotency_key: key }),
    onSuccess: () => {
      close()
      void client.invalidateQueries({ queryKey: ["incidents"] })
      void client.invalidateQueries({ queryKey: ["incidentDecisions"] })
    }
  })
  if (preview.data && preview.data.display_id !== reference) return <p role="alert">{t("unavailable")}</p>
  return (
    <div className="space-y-3">
      {preview.data ? (
        <>
          <p>{t("shareEvidence", { count: preview.data.readers })}</p>
          <p className="whitespace-pre-wrap rounded-lg border border-border bg-surface-muted p-3">{preview.variables}</p>
          <div className="flex flex-wrap gap-2">
            <Button disabled={save.isPending} onClick={() => save.mutate()}>
              {t("attach_evidence")}
            </Button>
            <Button
              variant="secondary"
              disabled={save.isPending}
              onClick={() => {
                preview.reset()
                save.reset()
              }}
            >
              {t("edit")}
            </Button>
          </div>
        </>
      ) : (
        <>
          <label className="block">
            {t("fields.evidence")}
            <Textarea value={text} onChange={(event) => setText(event.target.value)} disabled={preview.isPending} />
          </label>
          <Button disabled={preview.isPending || !text.trim()} onClick={() => preview.mutate(text.trim())}>
            {t("previewEvidence")}
          </Button>
        </>
      )}
      {(save.isError || preview.isError) && <p role="alert">{t("failed")}</p>}
    </div>
  )
}

export function Publish({ reference, close, upload, audience }: Props & { upload: boolean; audience: { readers: number; revision: string } }) {
  // A background refresh must never change the audience of an in-progress draft.
  const [{ readers, revision }] = useState(audience)
  const { t } = useT("incidents")
  const client = useQueryClient()
  const attachment = useAttachment()
  const path = "/api/v1/app/incidents/" + reference
  const save = useMutation({
    gcTime: 0,
    mutationFn: async (fields: FormData) => {
      const body = String(fields.get("body"))
      if (upload) {
        const form = attachment.form(body)
        if (!form) throw new Error(t("uploadFailed"))
        form.set("response_revision", revision)
        return postForm(path + "/media", form)
      }
      const time = fields.get("occurred_at")
      return postJson(path + "/timeline", {
        operation: "event",
        body,
        response_revision: revision,
        occurred_at: time ? new Date(String(time)).toISOString() : undefined
      })
    },
    onSuccess: () => {
      close()
      void client.invalidateQueries({ queryKey: ["incidents"] })
    }
  })
  return (
    <form
      {...(upload ? attachment.handlers : {})}
      onSubmit={(event) => {
        event.preventDefault()
        save.mutate(new FormData(event.currentTarget))
      }}
    >
      <fieldset className="min-w-0 space-y-3" disabled={save.isPending}>
        <p>{t("shareEvidence", { count: readers })}</p>
        <label className="block">
          {t(upload ? "caption" : "markdown")}
          <Textarea required name="body" />
        </label>
        {upload ? (
          attachment.picker
        ) : (
          <label className="block">
            {t("occurred")}
            <Input name="occurred_at" type="datetime-local" step="1" />
          </label>
        )}
        <Button type="submit" disabled={upload && (attachment.invalid || !attachment.selected)}>
          {t(upload ? "attachFile" : "event")}
        </Button>
      </fieldset>
      {save.isError && (
        <p role="alert">
          {t(save.error instanceof ApiError && save.error.status === 409 ? "commands.refreshAudience" : upload ? "uploadFailed" : "responseFailed")}
        </p>
      )}
    </form>
  )
}

export function Download({ reference }: { reference: string }) {
  const { t } = useT("incidents")
  const [before, setBefore] = useState<number>()
  const endpoint = "/api/v1/app/incidents/" + reference + "/media"
  const { data, isError } = useQuery({
    queryKey: ["incidents", endpoint, before],
    queryFn: ({ signal }) => getJson<{ items: Attachment[]; next_before?: number }>(endpoint + (before ? "?before=" + before : ""), { signal }),
    retry: false,
    gcTime: 0
  })
  if (isError || data?.items.length === 0) return <p role="alert">{t("unavailable")}</p>
  return (
    <div className="space-y-4">
      {data?.items.map((file) => (
        <FilePreview key={file.id} file={file} endpoint={endpoint} />
      ))}
      {before && <Button onClick={() => setBefore(undefined)}>{t("latest")}</Button>}
      {data?.next_before && <Button onClick={() => setBefore(data.next_before)}>{t("olderEntries")}</Button>}
    </div>
  )
}
