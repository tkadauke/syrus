import { useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { ApiError, getJson, postJson } from "@app/api/client"
import { Button, Input, Notice, Page, Section, Select, Text } from "@app/components/ui"
import { usePageTitle } from "@app/hooks/usePageTitle"
import { useT } from "@app/hooks/useT"

const path = "/api/v1/app/admin/data_invariants/rules"
const queryKey = ["admin", "data_invariants", "rules"]

type Rule = {
  id: number
  name: string
  state: "draft" | "enabled" | "disabled" | "invalid"
  active_version_id: number | null
  recovery: string | null
  versions: { id: number; number: number; incremental: boolean }[]
}

function RuleControls({ rule }: { rule: Rule }) {
  const { t } = useT("data_invariants")
  const client = useQueryClient()
  const [operation, setOperation] = useState("")
  const [from, setFrom] = useState("")
  const [versionId, setVersionId] = useState(rule.versions.at(-1)?.id)
  const version = rule.versions.find((item) => item.id === versionId)
  const mutation = useMutation({
    mutationFn: (action: "activate" | "disable") =>
      postJson(
        `${path}/${rule.id}/${action}`,
        action === "activate"
          ? {
              version_id: versionId,
              operation,
              from_check_id: operation === "rewind" ? from : undefined
            }
          : {}
      ),
    onSettled: () => client.invalidateQueries({ queryKey })
  })
  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>{rule.name}</Section.Title>
        <Text>{t(rule.state)}</Text>
        {rule.state === "enabled" && (
          <Button variant="secondary" disabled={mutation.isPending} onClick={() => mutation.mutate("disable")}>
            {t("disable")}
          </Button>
        )}
      </Section.Header>
      {rule.state !== "enabled" && <Text muted>{t("suspended")}</Text>}
      {rule.recovery && <Notice tone="warning">{rule.recovery}</Notice>}
      {version && (
        <div className="flex flex-wrap items-end gap-3">
          <label>
            {t("version")}
            <Select
              value={versionId}
              onChange={(event) => {
                setVersionId(Number(event.target.value))
                setOperation("")
              }}
            >
              {rule.versions.map((item) => (
                <option key={item.id} value={item.id}>
                  {item.number} {item.id === rule.active_version_id ? t("current") : ""}
                </option>
              ))}
            </Select>
          </label>
          <label>
            {t("cursor")}
            <Select value={operation} onChange={(event) => setOperation(event.target.value)}>
              <option value="">{t("choose")}</option>
              {rule.active_version_id && version.incremental && <option value="resume">{t("resume")}</option>}
              {rule.active_version_id && version.incremental && <option value="rewind">{t("rewind")}</option>}
              <option value="full_reset">{t("reset")}</option>
            </Select>
          </label>
          {operation === "rewind" && (
            <label>
              {t("check")}
              <Input type="number" min="1" value={from} onChange={(event) => setFrom(event.target.value)} />
            </label>
          )}
          <Button
            variant="primary"
            onClick={() => mutation.mutate("activate")}
            disabled={mutation.isPending || !operation || (operation === "rewind" && !/^[1-9]\d*$/.test(from))}
          >
            {t("activate")}
          </Button>
        </div>
      )}
      {mutation.isError && <Notice tone="danger">{mutation.error instanceof ApiError ? mutation.error.message : t("error")}</Notice>}
    </Section.Root>
  )
}

export default function AdminRules() {
  const { t } = useT("data_invariants")
  usePageTitle(t("title"))
  const rules = useQuery({ queryKey, queryFn: () => getJson<{ rules: Rule[] }>(path) })
  return (
    <Page.Root aria-label={t("title")} gutter="responsive" size="wide">
      <Page.Header>
        <Page.Title>{t("title")}</Page.Title>
        <Page.Description>{t("description")}</Page.Description>
      </Page.Header>
      {rules.isPending && <Notice>{t("loading")}</Notice>}
      {rules.isError && <Notice tone="danger">{t("error")}</Notice>}
      {rules.data?.rules.length === 0 && <Notice>{t("empty")}</Notice>}
      {rules.data?.rules.map((rule) => (
        <RuleControls key={`${rule.id}-${rule.state}-${rule.versions.at(-1)?.id}-${rule.active_version_id}`} rule={rule} />
      ))}
    </Page.Root>
  )
}
