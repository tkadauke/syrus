import { useConfirm } from "@app/hooks/useConfirm"
import { createContext, useContext, useState } from "react"
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { useLocation, useNavigate } from "react-router-dom"
import { postJson } from "@app/api/client"
import { Button, Checkbox, Input, Notice, Section, Text, Textarea } from "@app/components/ui"
import { useT } from "@app/hooks/useT"

export const root = "/data_invariants"
export const api = "/api/v1/app" + root

export type Report = {
  status?: string
  warnings?: string[]
  rows?: number
  bytes?: number
  duration_ms?: number
  explain?: { full_scans: number; index_scans: number }
}
type Result = Report & { state?: string; test?: Report; version_id?: number; rule_id?: number; check_id?: number; target?: { id: number } }

export const ActionCompletion = createContext<((outcome: "report" | "saved" | "cancelled") => void) | null>(null)

export const ActionReview = createContext<((open: boolean) => void) | null>(null)

export function useActionConfirm() {
  const setReviewing = useContext(ActionReview)
  const { confirm, dialog } = useConfirm()
  return {
    dialog,
    async confirm(options: Parameters<typeof confirm>[0]) {
      setReviewing?.(true)
      try {
        return await confirm(options)
      } finally {
        setReviewing?.(false)
      }
    }
  }
}

export function useAction() {
  const complete = useContext(ActionCompletion)
  const client = useQueryClient()
  const { pathname, search } = useLocation()
  const navigate = useNavigate()
  const intent = new URLSearchParams(search).get("intent")
  return useMutation({
    gcTime: 0,
    mutationFn: ({ path, body }: { path: string; body: unknown }) => postJson<Result>(api + path + (intent ? search : ""), body),
    onSuccess: (result, { path }) => {
      if (complete) {
        if (path.endsWith("/test")) {
          if ((intent === "preview" || intent === "test") && result.status === "ok") complete("report")
        } else if (!result.status || result.status === "filed") complete("saved")
      } else if (intent && !path.endsWith("/test") && !result.status && intent !== "create_target" && intent !== "publish" && intent !== "create_rule") {
        navigate(pathname, { replace: true })
      }
    },
    onSettled: () => {
      if (intent) return
      void client.invalidateQueries({ queryKey: [root] })
    }
  })
}

export function Feedback({ action }: { action: ReturnType<typeof useAction> }) {
  const { t } = useT("data_invariants")
  if (action.isError) return <Notice tone="danger">{t("error")}</Notice>
  if (!action.data) return null
  return <TestReport report={action.data.test ?? action.data} status={action.data.status} />
}

export function TestReport({ report, status = report.status }: { report: Report; status?: string }) {
  const { t } = useT("data_invariants")
  return (
    <div className="space-y-2" role="status">
      <Notice tone={status && status !== "ok" ? "danger" : "info"}>
        {status ? t("testResult", { status }) : t("saved")}
        {report.rows != null && <div>{t("metrics", report)}</div>}
        {report.explain && <div>{t("plan", report.explain)}</div>}
      </Notice>
      {report.warnings?.map((warning) => (
        <Notice key={warning} tone="warning">
          {t(warning)}
        </Notice>
      ))}
    </div>
  )
}

export type Draft = {
  sql: string
  identity_columns: string[]
  pagination?: object
  cursor?: object
  parameters?: object[]
  discriminator_column?: string
  settings?: object
  consistency?: string
}

function parseOptions(text: string): unknown {
  return JSON.parse(text, (_key, value: unknown) => {
    if (typeof value === "number" && !Number.isSafeInteger(value)) throw new RangeError()
    return value
  })
}

const json = (value: unknown) => JSON.stringify(value, null, 2)
export function Editor({ path, initial, number, save }: { path: string; initial?: Draft; number?: number; save: boolean }) {
  const { t } = useT("data_invariants")
  const navigate = useNavigate()
  const action = useAction()
  const { confirm, dialog } = useActionConfirm()
  const inDialog = useContext(ActionCompletion)
  const publishing = new URLSearchParams(useLocation().search).get("intent") === "publish"
  const [name, setName] = useState("")
  const [confirmed, setConfirmed] = useState(false)
  const { sql: statement, identity_columns, pagination, cursor, ...options } = initial ?? { sql: "", identity_columns: ["id"] }
  const [sql, setSql] = useState(statement)
  const [keys, setKeys] = useState(identity_columns.join(", "))
  const [page, setPage] = useState(json(pagination ?? null))
  const [bounds, setBounds] = useState(json(cursor ?? null))
  const [extra, setExtra] = useState(json(options))
  const [invalid, setInvalid] = useState<"badJson" | "unsafeInteger" | null>(null)

  async function submit(test: boolean) {
    try {
      const settings = parseOptions(extra)
      if (!settings || Array.isArray(settings) || typeof settings !== "object") throw new SyntaxError()
      const draft = {
        ...settings,
        sql,
        identity_columns: keys.split(",").map((key) => key.trim()),
        pagination: parseOptions(page),
        cursor: parseOptions(bounds)
      }
      if (
        !test &&
        publishing &&
        !(await confirm({
          message: t("commands.review", { action: t("commands.publish") }),
          content: (
            <div>
              <Text>{t("publishEffect")}</Text>
              {t("rules")} #{path.split("/").at(-1)} · {t("version")} {number! + 1}
              <pre className="max-h-60 overflow-auto whitespace-pre-wrap">{json(draft)}</pre>
            </div>
          )
        }))
      )
        return
      setInvalid(null)
      action.mutate(
        {
          path: path + (test ? "/test" : number ? "/versions" : "/rules"),
          body: { draft, name, expected_number: number, confirm_same_identity: confirmed }
        },
        {
          onSuccess: (result) => {
            if (inDialog || !result.rule_id) return
            const { status, warnings, rows, bytes, duration_ms, explain } = result.test ?? {}
            navigate(root + "/rules/" + result.rule_id, {
              state: { publishedVersion: result.version_id, report: { status, warnings, rows, bytes, duration_ms, explain } }
            })
          }
        }
      )
    } catch (error) {
      if (error instanceof RangeError) setInvalid("unsafeInteger")
      else if (error instanceof SyntaxError) setInvalid("badJson")
      else throw error
    }
  }

  return (
    <Section.Root>
      {!inDialog && (
        <Section.Header>
          <Section.Title>{t(number ? "edit" : "newRule")}</Section.Title>
        </Section.Header>
      )}
      <div className="grid gap-3">
        {!number && save && (
          <label>
            {t("name")}
            <Input value={name} maxLength={120} onChange={(e) => setName(e.target.value)} />
          </label>
        )}
        <label>
          {t("sql")}
          <Textarea className="font-mono" rows={5} value={sql} onChange={(e) => setSql(e.target.value)} />
        </label>
        <label>
          {t("identity")}
          <Input value={keys} onChange={(e) => setKeys(e.target.value)} />
        </label>
        <div className="grid gap-3 md:grid-cols-2">
          <label>
            {t("pagination")}
            <Textarea className="font-mono" rows={5} value={page} onChange={(e) => setPage(e.target.value)} />
            <Text muted>{'{"columns":["id"],"page_size":50}'}</Text>
          </label>
          <label>
            {t("incremental")}
            <Textarea className="font-mono" rows={5} value={bounds} onChange={(e) => setBounds(e.target.value)} />
            <Text muted>{'{"strategy":"append_only","columns":["id"],"overlap":0}'}</Text>
          </label>
        </div>
        <label>
          {t("options")}
          <Textarea className="font-mono" rows={5} value={extra} onChange={(e) => setExtra(e.target.value)} />
        </label>
        {number && <Checkbox label={t("confirm")} checked={confirmed} onChange={(e) => setConfirmed(e.target.checked)} />}
        <div className="flex flex-wrap gap-2">
          <Button variant="secondary" disabled={!sql || action.isPending} onClick={() => submit(true)}>
            {t("test")}
          </Button>
          {save && (
            <Button variant="primary" disabled={!sql || (!number && !name) || action.isPending} onClick={() => submit(false)}>
              {t("publish")}
            </Button>
          )}
        </div>
        {dialog}
        {invalid && <Notice tone="danger">{t(invalid)}</Notice>}
        <Feedback action={action} />
      </div>
    </Section.Root>
  )
}
