import { useActionPublisher, type ActionTarget } from "@app/pluginSdk"
import { useConfirm } from "@app/hooks/useConfirm"
import { FileJob, JobLinks } from "./JobLinks"
import { JobPolicyEditor, type PolicyEditor } from "./JobPolicyEditor"
import { useContext, useState, type ReactNode } from "react"
import { useQuery } from "@tanstack/react-query"
import { Link, useLocation, useNavigate, useParams } from "react-router-dom"
import { UnderlineTabs } from "@app/components/Tabs"
import { ApiError, getJson } from "@app/api/client"
import { Button, Checkbox, Input, Notice, Page, Section, Select, Text } from "@app/components/ui"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useT } from "@app/hooks/useT"
import { Controls, ViolationList, ViolationDetail, type ViolationPayload } from "./Violations"
import { ActionCompletion, api, root, Editor, Feedback, TestReport, useAction, type Draft, type Report } from "./Editor"

type Named = { id: number; name: string }
type Connection = { id: number; engine: string; label?: string; database?: string; schema?: string }
type Options = { connections?: Connection[]; management_path?: string }
type Target = Named &
  Options & {
    replica?: boolean
    reset_required?: boolean
    adapter: string
    actions: string[]
    in_use: boolean
    connection_id?: number
    replica_connection_id?: number
    max_concurrent_checks: number
    max_pending_checks: number
  }
type Version = {
  target?: Target
  id: number
  number: number
  incremental: boolean
  strategy: string
  created_at: string
  definition: object
  editable: boolean
  draft?: Draft
}
type Rule = Named & {
  job_policy: string
  policy_editor?: PolicyEditor
  state: string
  target_id: number
  interval_seconds: number
  active_version_id: number | null
  pending_cursor_operation: string | null
  invalid_reason?: string
  recovery: string | null
  versions: Version[]
  actions: string[]
  checks: boolean
  violations: boolean
}
type Check = {
  id: number
  rule_id: number
  rule_version_id: number
  version: number
  state: string
  outcome: string
  trigger_kind: string
  scheduled_at: string
  cursor: { lower_set: boolean; upper_set: boolean; operation: string; checkpoint_set: boolean }
  lower?: string[]
  upper?: string[]
  failure?: { code: string }
  can_view_violations: boolean
  can_view_rule: boolean
  truncated: boolean
  pages_completed: number
  rows_processed: number
  bytes_processed: number
  duration_ms: number
  query_ms: number
  deferrals: number
  violation_count: number
  started_at: string
  finished_at: string
}
type Access = { violations: boolean; rules: boolean; checks: boolean; targets: boolean; create_target: boolean; local_target: boolean }
type Payload = ViolationPayload &
  Options & {
    current?: ActionTarget
    rules?: Rule[]
    rule?: Rule
    targets?: Target[]
    target?: Target
    versions?: Version[]
    version?: Version
    checks?: Check[]
    check?: Check
    cursor_check?: Check
    next_before_id?: number
  }

function Panel({ title, children }: { title: string; children: ReactNode }) {
  const inDialog = useContext(ActionCompletion)
  if (inDialog) return <div className="grid min-w-0 gap-3 break-words">{children}</div>
  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>{title}</Section.Title>
      </Section.Header>
      <div className="grid min-w-0 gap-3 break-words">{children}</div>
    </Section.Root>
  )
}

function connectionSummary(item: Connection) {
  return [item.label, "#" + item.id, item.engine, item.database, item.schema].filter(Boolean).join(" · ")
}

function TargetForm({ target, local, options, onSelection }: { target?: Target; local?: boolean; options: Options; onSelection?: (pending: boolean) => void }) {
  const { t } = useT("data_invariants")
  const action = useAction()
  const navigate = useNavigate()
  const inDialog = useContext(ActionCompletion)
  const [name, setName] = useState(target?.name ?? "")
  const [adapter, setAdapter] = useState(target?.adapter ?? "postgresql")
  const [ref, setRef] = useState("")
  const [replica, setReplica] = useState("")
  const [confirmed, setConfirmed] = useState(false)
  const choices = options.connections?.filter((item) => item.engine === adapter) ?? []
  const replicas = choices.filter((item) => String(item.id) !== ref)
  const reset = !!target?.reset_required && !!ref
  const canReset = ["edit", "test", "activate", "cursor"].every((action) => target?.actions.includes(action))
  const primaryChoice = choices.find((item) => String(item.id) === ref)
  const replicaChoice = replicas.find((item) => String(item.id) === replica)
  const invalid = (!!ref && !primaryChoice) || (target?.replica && !!ref && !replicaChoice)
  const picker = (secondary: boolean) => {
    const items = secondary ? replicas : choices
    const selected = secondary ? replicaChoice : primaryChoice
    const summaryId = secondary ? "replica-summary" : "connection-summary"
    return (
      <div className="grid min-w-0 gap-1">
        <label className="min-w-0">
          {t(secondary ? "replicaPicker" : "reference")}
          <Select
            value={secondary ? replica : ref}
            disabled={!items.length}
            aria-describedby={selected ? summaryId : "connection-hint"}
            onChange={(e) => {
              setConfirmed(false)
              if (secondary) setReplica(e.target.value)
              else {
                onSelection?.(!!e.target.value)
                setRef(e.target.value)
                setReplica("")
              }
            }}
          >
            <option value="">{t("selectConnection")}</option>
            {items.map((item) => (
              <option key={item.id} value={item.id}>
                {connectionSummary(item)}
              </option>
            ))}
          </Select>
        </label>
        {selected && (
          <Text id={summaryId} className="min-w-0 whitespace-normal [overflow-wrap:anywhere]">
            {connectionSummary(selected)}
          </Text>
        )}
      </div>
    )
  }
  return (
    <Panel title={t(target ? "connection" : "newTarget")}>
      <label>
        {t("name")}
        <Input value={name} maxLength={120} onChange={(e) => setName(e.target.value)} />
      </label>
      {!target && (
        <label>
          {t("adapter")}
          <Select
            value={adapter}
            onChange={(e) => {
              setAdapter(e.target.value)
              setRef("")
            }}
          >
            {["postgresql", "mysql"].map((a) => (
              <option key={a}>{a}</option>
            ))}
            {local && <option value="syrus">Syrus</option>}
          </Select>
        </label>
      )}
      {target && adapter !== "syrus" && (
        <div>
          <Text>{target.connection_id ? t("currentConnection", { id: target.connection_id }) : t("connectionUnavailable")}</Text>
          {target.replica_connection_id && <Text>{t("replicaConnection", { id: target.replica_connection_id })}</Text>}
        </div>
      )}
      {adapter !== "syrus" && (
        <div className="grid min-w-0 gap-2">
          {(!target?.reset_required || canReset) && (
            <>
              {picker(false)}
              {target?.replica && ref && picker(true)}
              <Text muted id="connection-hint">
                {t(!choices.length ? "noConnections" : target ? "keepConnection" : "findConnection")}
              </Text>
            </>
          )}
          {options.management_path && (
            <Link target={inDialog ? "_blank" : undefined} to={options.management_path}>
              {t("manageProfiles")}
            </Link>
          )}
          {reset && (
            <>
              <Notice tone="warning">{t("resetWarning")}</Notice>
              <Checkbox label={t("confirmReset")} checked={confirmed} onChange={(e) => setConfirmed(e.target.checked)} />
            </>
          )}
        </div>
      )}
      <Button
        variant="primary"
        disabled={!name || invalid || (reset && !confirmed) || (!target && adapter !== "syrus" && !ref) || action.isPending}
        onClick={() =>
          action.mutate(
            {
              path: target ? "/targets/" + target.id : "/targets",
              body: {
                name,
                adapter,
                connection_id: ref || undefined,
                replica_connection_id: replica || undefined,
                confirm_reset: reset ? confirmed : undefined
              }
            },
            {
              onSuccess: (result) => {
                setRef("")
                setReplica("")
                setConfirmed(false)
                onSelection?.(false)
                if (!inDialog && !target && result.target) navigate(root + "/targets/" + result.target.id)
              }
            }
          )
        }
      >
        {t("save")}
      </Button>
      {adapter !== "syrus" && action.error instanceof ApiError && action.error.status === 404 ? (
        <Notice tone="danger">{t("connectionError")}</Notice>
      ) : (
        <Feedback action={action} />
      )}
    </Panel>
  )
}

function RuleControls({ rule, intent }: { rule: Rule; intent?: string }) {
  const { confirm, dialog } = useConfirm()
  const { t } = useT("data_invariants")
  const navigate = useNavigate()
  const action = useAction()
  const inDialog = useContext(ActionCompletion)
  const publication = useLocation().state as { publishedVersion?: number; report?: Report } | null
  const [operation, setOperation] = useState("")
  const [from, setFrom] = useState("")
  const [interval, setIntervalValue] = useState(String(rule.interval_seconds))
  const [versionId, setVersionId] = useState(rule.versions.at(-1)?.id)
  const version = rule.versions.find((v) => v.id === versionId)
  const can = (permission: string) => rule.actions.includes(permission)
  const path = "/rules/" + rule.id
  const invoke = (name: string, body: object) =>
    action.mutate(
      { path: path + "/" + name, body },
      {
        onSuccess: (result) => {
          if (name === "activate" && !result.status) {
            setOperation("")
            setFrom("")
          }
          if (rule.checks && result.check_id) navigate(root + "/checks/" + result.check_id)
        }
      }
    )
  return (
    <Panel title={rule.name}>
      <div className="flex flex-wrap gap-3">
        <Text>{t(rule.state)}</Text>
        <Link target={inDialog ? "_blank" : undefined} to={root + "/targets/" + rule.target_id}>
          {t("target")} #{rule.target_id}
        </Link>
        {!inDialog && rule.violations && <Link to={root + "/violations?rule_id=" + rule.id}>{t("violation_count")}</Link>}
        {!inDialog && rule.checks && <Link to={root + "/checks?rule_id=" + rule.id}>{t("checks")}</Link>}
        <Text>{t("every", { seconds: rule.interval_seconds })}</Text>
      </div>
      {rule.state !== "enabled" && <Text muted>{t("suspended")}</Text>}
      {rule.recovery && <Notice tone="warning">{rule.recovery}</Notice>}
      {rule.pending_cursor_operation && (
        <Notice>
          {t("pending")} {t(rule.pending_cursor_operation)}
        </Notice>
      )}
      <div className="flex flex-wrap items-end gap-3">
        {!intent && rule.state === "enabled" && can("activate") && (
          <Button variant="secondary" disabled={action.isPending} onClick={() => invoke("disable", { version_id: rule.active_version_id })}>
            {t("disable")}
          </Button>
        )}
        {!intent && rule.state === "enabled" && can("run") && (
          <Button variant="secondary" disabled={action.isPending} onClick={() => invoke("checks", { version_id: rule.active_version_id })}>
            {t("run")}
          </Button>
        )}
        {(!intent || intent === "schedule") && can("edit") && can("activate") && (
          <>
            <label>
              {t("interval")}
              <Input type="number" min="1" value={interval} onChange={(e) => setIntervalValue(e.target.value)} />
            </label>
            <Button
              variant={intent ? "primary" : "secondary"}
              disabled={action.isPending || !/^[1-9]\d*$/.test(interval)}
              onClick={() => invoke("schedule", { interval_seconds: interval })}
            >
              {t("schedule")}
            </Button>
          </>
        )}
      </div>
      {intent !== "schedule" && version && rule.invalid_reason !== "connection_changed" && can("test") && (
        <div className="flex flex-wrap items-end gap-3">
          <label>
            {t("version")}
            <Select
              value={versionId}
              onChange={(e) => {
                setVersionId(Number(e.target.value))
                setOperation("")
              }}
            >
              {rule.versions.map((v) => (
                <option key={v.id} value={v.id}>
                  {v.number} {v.id === rule.active_version_id ? t("current") : ""}
                </option>
              ))}
            </Select>
          </label>
          <Button variant="secondary" disabled={action.isPending} onClick={() => invoke("test", { version_id: versionId })}>
            {t("test")}
          </Button>
          {intent !== "test" && can("activate") && (
            <>
              <label>
                {t("cursor")}
                <Select value={operation} onChange={(e) => setOperation(e.target.value)}>
                  <option value="">{t("choose")}</option>
                  {rule.active_version_id && (version.incremental || rule.active_version_id === versionId) && <option value="resume">{t("resume")}</option>}
                  {rule.active_version_id && version.incremental && can("cursor") && <option value="rewind">{t("rewind")}</option>}
                  {can("cursor") && <option value="full_reset">{t("reset")}</option>}
                </Select>
              </label>
              {operation === "rewind" && (
                <label>
                  {t("check")}
                  <Input type="number" min="1" value={from} onChange={(e) => setFrom(e.target.value)} />
                </label>
              )}
              <Button
                variant="primary"
                disabled={action.isPending || !operation || (operation === "rewind" && !/^[1-9]\d*$/.test(from))}
                onClick={async () => {
                  if (
                    intent &&
                    !(await confirm({
                      message: t("commands.review", { action: t("commands.activate") }),
                      content: (
                        <div className="grid gap-2">
                          <Text>{t("activateEffect")}</Text>
                          <Text>
                            {rule.name} #{rule.id} · {t("version")} {version.number} · {t(operation === "full_reset" ? "reset" : operation)}{" "}
                            {operation === "rewind" && from}
                          </Text>
                        </div>
                      )
                    }))
                  )
                    return
                  invoke("activate", { version_id: versionId, operation, from_check_id: operation === "rewind" ? from : undefined })
                }}
              >
                {t("activate")}
              </Button>
            </>
          )}
        </div>
      )}
      {dialog}
      {action.isIdle && publication?.report && publication.publishedVersion === versionId && <TestReport report={publication.report} />}
      <Feedback action={action} />
    </Panel>
  )
}

function Bounds({ check }: { check: Check }) {
  const { t } = useT("data_invariants")
  return (
    <div className="flex flex-wrap gap-4">
      {(["lower", "upper"] as const).map((side) => (
        <Text key={side}>
          {t(side)} {check[side]?.join(", ") ?? (check.cursor[(side + "_set") as "lower_set" | "upper_set"] ? t("masked") : "—")}
        </Text>
      ))}
      <Text>
        {t("checkpoint")} {t(check.cursor.checkpoint_set ? "yes" : "no")}
      </Text>
      {check.cursor.operation && <Text>{t(check.cursor.operation)}</Text>}
    </div>
  )
}

function CheckDetail({ check }: { check: Check }) {
  const { t } = useT("data_invariants")
  return (
    <Panel title={t("history") + " #" + check.id}>
      <div className="flex flex-wrap gap-3">
        <Text>{t(check.outcome)}</Text>
        <Text>{t(check.state)}</Text>
        {check.can_view_violations && <Link to={root + "/violations?check_id=" + check.id}>{t("violation_count")}</Link>}
        {check.can_view_rule ? (
          <Link to={root + "/rules/" + check.rule_id + "/versions/" + check.rule_version_id}>
            {t("version")} {check.version}
          </Link>
        ) : (
          <Text>
            {t("version")} {check.version}
          </Text>
        )}
      </div>
      <Bounds check={check} />
      <dl className="grid grid-cols-2 gap-4 md:grid-cols-4">
        {(
          [
            "trigger_kind",
            "scheduled_at",
            "started_at",
            "finished_at",
            "pages_completed",
            "rows_processed",
            "bytes_processed",
            "violation_count",
            "duration_ms",
            "query_ms",
            "deferrals",
            "truncated"
          ] as const
        ).map((key) => (
          <div key={key}>
            <dt>
              <Text muted>{t(key)}</Text>
            </dt>
            <dd>{key === "truncated" ? t(check.truncated ? "yes" : "no") : key === "trigger_kind" ? t(check.trigger_kind) : (check[key] ?? "—")}</dd>
          </div>
        ))}
      </dl>
      {check.failure && (
        <Notice tone="warning">
          {t("failure")} <code>{check.failure.code}</code>
        </Notice>
      )}
    </Panel>
  )
}

function useResource<T>(path: string, refresh?: (data: T) => boolean) {
  return useQuery({
    queryKey: [root, path],
    queryFn: ({ signal }) => getJson<T>(api + path, { signal }),
    retry: false,
    gcTime: 0,
    refetchInterval: (query) => (query.state.data && refresh?.(query.state.data) ? 5000 : false)
  })
}

function Content({ path, access }: { path: string; access: Access }) {
  const { t } = useT("data_invariants")
  const inDialog = useContext(ActionCompletion)
  const { rule_id } = useParams()
  const [selecting, setSelecting] = useState(false)
  const { search, pathname } = useLocation()
  const query = new URLSearchParams(search)
  const resource = useResource<Payload>(path + search, (data) => !!data.check && !data.check.finished_at)
  useActionPublisher(resource.data?.current && !resource.isError ? { current: resource.data.current } : {})
  if (resource.isPending) return <Notice>{t("loading")}</Notice>
  if (resource.isError) return <Notice tone="danger">{t("error")}</Notice>
  const { rules, rule, targets, target, versions, version, checks, check, cursor_check, next_before_id } = resource.data
  const intent = query.get("intent")
  if (intent) {
    const { filing, violation } = resource.data
    const forms: Record<string, () => ReactNode> = {
      create_target: () => targets && access.create_target && <TargetForm options={resource.data} local={access.local_target} />,
      update_target: () => target?.actions.includes("connections") && <TargetForm target={target} options={target} />,
      create_rule: () => target?.actions.includes("edit") && target.actions.includes("test") && <Editor path={path} save />,
      preview: () => target?.actions.includes("test") && <Editor path={path} save={false} />,
      publish: () => version?.editable && version.draft && <Editor initial={version.draft} number={version.number} path={path} save />,
      test: () => rule && <RuleControls rule={rule} intent={intent} />,
      activate: () => rule && <RuleControls rule={rule} intent={intent} />,
      schedule: () => rule && <RuleControls rule={rule} intent={intent} />,
      job_policy: () => rule?.policy_editor && <JobPolicyEditor id={rule.id} initial={rule.job_policy} editor={rule.policy_editor} />,
      disposition: () => violation?.decide && <Controls record={violation} classify />,
      file_job: () => filing && violation?.id === filing.violation_id && <FileJob proposal={filing} reviewing />
    }
    const form = Object.hasOwn(forms, intent) && forms[intent]()
    if (!form) return <Notice tone="danger">{t("error")}</Notice>
    if (inDialog)
      return (
        <div className="grid min-w-0 gap-4">
          {resource.data.current && (
            <Text muted>
              {rule?.name ?? target?.name ?? t("violation")} #{resource.data.current.id}
            </Text>
          )}
          {form}
        </div>
      )
    return (
      <Panel title={t("commands." + intent)}>
        <div className="flex flex-wrap justify-between gap-2">
          <Text>
            {rule?.name ?? target?.name ?? (violation && t("violation"))} {resource.data.current && "#" + resource.data.current.id}
          </Text>
          <Link to={pathname}>{t("cancelJob")}</Link>
        </div>
        {form}
      </Panel>
    )
  }
  query.set("before_id", String(next_before_id))
  return (
    <>
      {resource.data.violations && <ViolationList data={resource.data} />}
      {resource.data.violation && <ViolationDetail data={resource.data} record={resource.data.violation} />}
      {targets && (
        <Panel title={t("targets")}>
          {targets.map((item) => (
            <Link key={item.id} to={root + "/targets/" + item.id}>
              {item.name} · {item.adapter}
            </Link>
          ))}
          {!targets.length && <Text muted>{t("none")}</Text>}
        </Panel>
      )}
      {targets && access.create_target && <TargetForm options={resource.data} local={access.local_target} />}
      {target && (
        <>
          <Panel title={target.name}>
            <Text>
              {target.adapter} · {t("capacity", target)}
            </Text>
          </Panel>
          {target.actions.includes("connections") && <TargetForm options={target} target={target} onSelection={setSelecting} />}
          {target.actions.includes("test") && (
            <fieldset disabled={selecting} className="min-w-0">
              <Editor path={path} save={target.actions.includes("edit")} />
            </fieldset>
          )}
        </>
      )}
      {rules && (
        <Panel title={t("rules")}>
          {rules.length === 0 && <Text muted>{t("empty")}</Text>}
          {rules.map((item) => (
            <Link key={item.id} className="flex flex-wrap justify-between gap-2" to={root + "/rules/" + item.id}>
              <strong>{item.name}</strong>
              {item.state && (
                <Text>
                  {t(item.state)} · {t("every", { seconds: item.interval_seconds })}
                </Text>
              )}
            </Link>
          ))}
        </Panel>
      )}
      {rule && (
        <>
          <RuleControls key={rule.id + "-" + rule.versions.at(-1)?.id} rule={rule} />
          {rule.policy_editor && (
            <Panel title={t("policyTitle")}>
              <JobPolicyEditor key={rule.id + rule.job_policy} id={rule.id} initial={rule.job_policy} editor={rule.policy_editor} />
            </Panel>
          )}
          <JobLinks data={resource.data} showEpisodes={rule.violations} />
          {cursor_check && (
            <Panel title={t("cursor")}>
              <Bounds check={cursor_check} />
              <Link to={root + "/checks/" + cursor_check.id}>
                {t("history")} #{cursor_check.id}
              </Link>
            </Panel>
          )}
          <Panel title={t("versions")}>
            {versions?.map((v) => (
              <Link key={v.id} to={root + path + "/versions/" + v.id}>
                {t("version")} {v.number} {v.id === rule.active_version_id ? t("current") : ""} · {t(v.strategy)} · {v.created_at}
              </Link>
            ))}
          </Panel>
        </>
      )}
      {version && (
        <>
          <Panel title={t("version") + " " + version.number}>
            <Link to={root + "/rules/" + rule_id}>
              {t("rules")} #{rule_id}
            </Link>
            <Text>{version.created_at}</Text>
            <pre className="whitespace-pre-wrap break-all">{JSON.stringify(version.draft ?? version.definition, null, 2)}</pre>
          </Panel>
          {version.target && <TargetForm options={version.target} target={version.target} onSelection={setSelecting} />}
          {version.draft && version.editable && (
            <fieldset disabled={selecting} className="min-w-0">
              <Editor initial={version.draft} number={version.number} path={"/rules/" + rule_id} save />
            </fieldset>
          )}
        </>
      )}
      {checks && (
        <Panel title={t("checks")}>
          {!checks.length && <Text muted>{t("none")}</Text>}
          {checks.map((item) => (
            <Link key={item.id} className="flex flex-wrap justify-between gap-2" to={root + "/checks/" + item.id}>
              <strong>
                #{item.id} · {t(item.trigger_kind)}
              </strong>
              <Text>{item.scheduled_at}</Text>
              <Text>
                {t(item.state)} · {t(item.outcome)}
              </Text>
            </Link>
          ))}
        </Panel>
      )}
      {check && <CheckDetail check={check} />}
      {next_before_id && <Link to={pathname + "?" + query.toString()}>{t("older")}</Link>}
    </>
  )
}

export function FormContent() {
  const { t } = useT("data_invariants")
  const { pathname } = useLocation()
  const access = useResource<Access>("")
  if (access.isPending) return <Notice>{t("loading")}</Notice>
  if (access.isError) return <Notice tone="danger">{t("error")}</Notice>
  return <Content path={pathname.slice(root.length)} access={access.data} />
}

export default function Rules() {
  const { t } = useT("data_invariants")
  usePageTitle(t("title"))
  const access = useResource<Access>("")
  const { pathname, search } = useLocation()
  const sections = (["rules", "targets", "checks", "violations"] as const).filter((key) => access.data?.[key])
  const path =
    pathname
      .replace(/^\/app-shell/, "")
      .slice(root.length)
      .replace(/\/$/, "") || "/" + sections[0]
  return (
    <Page.Root aria-label={t("title")} gutter="responsive" size="wide">
      <Page.Header>
        <Page.Title>{t("title")}</Page.Title>
        <Page.Description>{t("description")}</Page.Description>
      </Page.Header>
      <Page.Nav>
        <UnderlineTabs
          ariaLabel={t("title")}
          activeKey={path.split("/")[1]}
          className="flex flex-wrap border-b border-border"
          items={sections.map((key) => ({ key, label: t(key === "violations" ? "violation_count" : key), to: root + "/" + key }))}
        />
      </Page.Nav>
      {access.isPending ? (
        <Notice>{t("loading")}</Notice>
      ) : access.isError || !sections.length ? (
        <Notice tone="danger">{t("error")}</Notice>
      ) : (
        <Content key={path + search} path={path} access={access.data} />
      )}
    </Page.Root>
  )
}
