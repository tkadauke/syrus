import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { useLocation, useNavigate } from "react-router-dom"
import { useState } from "react"
import { operations, reviewRelease, runtimeOperations, type RuntimeOperation } from "../api/releaseOperations"
import { postForm, postJson } from "../api/client"
import { clearAdminPluginQuarantine } from "../api/adminPlugins"
import { SectionHeading } from "../components/Heading"
import { Button } from "../components/Button"
import { Checkbox, Input, Select, Surface } from "../components/ui"
import { useT } from "../hooks/useT"
import { errorMessage } from "../lib/errorMessage"

type Operation = RuntimeOperation | "importLockfile" | "clearQuarantine"
function isOperation(key: string, plugin: boolean): key is Operation {
  return plugin ? ["importLockfile", "clearQuarantine"].includes(key) : Object.hasOwn(runtimeOperations, key)
}

export function ReleaseOperation({ plugin = false }: { plugin?: boolean }) {
  const { search } = useLocation()
  const params = new URLSearchParams(search)
  const command = params.get("releaseAction") ?? ""
  if (!isOperation(command, plugin)) return null
  return <ReviewForm key={search} command={command} params={params} />
}

function ReviewForm({ command, params }: { command: Operation; params: URLSearchParams }) {
  const { t } = useT("admin")
  const navigate = useNavigate()
  const client = useQueryClient()
  const [confirmed, setConfirmed] = useState(false)
  const account = Number(params.get("account"))
  const id = params.get("id")
  const target = id ? { type: params.get("type") ?? "", revision: params.get("revision") ?? "", id } : undefined
  const review = useQuery({
    queryKey: ["release-review", params.toString()],
    queryFn: ({ signal }) => reviewRelease(command, account, target, signal),
    retry: false,
    gcTime: 0,
    refetchOnWindowFocus: false
  })
  const mutation = useMutation({
    retry: false,
    mutationFn: async (form: FormData): Promise<{ message?: string; state?: string } | undefined> => {
      if (command === "clearQuarantine") {
        await reviewRelease(command, account, target)
        await clearAdminPluginQuarantine(target!.id)
        return
      }
      if (command === "importLockfile") {
        await postForm("/api/v1/app/admin/plugin_installer/lockfile", form)
        return
      }
      if (command === "publishWorker") {
        form.set("account", String(account))
        await postForm(operations + runtimeOperations[command], form)
        return
      }
      const deadline = form.get("supported_until")
      return postJson(operations + runtimeOperations[command], {
        account,
        target,
        desired: review.data?.desired,
        reason: form.get("reason"),
        severity: form.get("severity"),
        supported_until: deadline ? new Date(String(deadline)).toISOString() : null
      })
    },
    onSuccess: () => client.invalidateQueries({ queryKey: ["admin"] })
  })
  const message = mutation.data?.message
  const text = (key: string) => t("releaseActions." + key)
  return (
    <Surface role="region" aria-label={text(command)}>
      <SectionHeading>{text(command)}</SectionHeading>
      {review.isPending && <p>{t("loading")}</p>}
      {(review.isError || mutation.isError) && <p role="alert">{errorMessage(review.error ?? mutation.error, text("failed"))}</p>}
      {review.data && !review.isError && !mutation.isSuccess && (
        <form
          className="mt-3 max-w-xl space-y-3 text-sm"
          onChange={() => setConfirmed(false)}
          onSubmit={(event) => {
            event.preventDefault()
            if (confirmed && !mutation.isPending) mutation.mutate(new FormData(event.currentTarget))
          }}
        >
          <p className="break-all font-mono">{review.data.label ?? (command === "advance" ? review.data.desired : null)}</p>
          <p className="text-warning">{text("effects." + command)}</p>
          {command === "importLockfile" && <Input aria-label={text("importLockfile")} name="lockfile" type="file" accept=".yaml,.yml" required />}
          {command === "publishWorker" && (
            <>
              <label className="block">
                {text("artifact")}
                <Input type="file" name="artifact" required />
              </label>
              <label className="block">
                Git SHA
                <Input name="git_sha" pattern="[a-f0-9]{7,40}" required />
              </label>
              <label className="block">
                SHA-256
                <Input name="artifact_sha256" pattern="[a-fA-F0-9]{64}" required />
              </label>
              <label className="block">
                {text("signature")}
                <Input name="artifact_signature" required />
              </label>
              <label className="block">
                {text("version")}
                <Input name="version" />
              </label>
            </>
          )}
          {command === "support" && (
            <label className="block">
              {text("deadline")}
              <Input name="supported_until" type="datetime-local" />
            </label>
          )}
          {command === "revoke" && (
            <>
              <label className="block">
                {text("reason")}
                <Input name="reason" required />
              </label>
              <label className="block">
                {text("severity")}
                <Select name="severity">
                  <option value="standard">{text("standard")}</option>
                  <option value="severe">{text("severe")}</option>
                </Select>
              </label>
            </>
          )}
          <label className="flex items-center gap-2">
            <Checkbox
              checked={confirmed}
              onChange={(event) => {
                event.stopPropagation()
                setConfirmed(event.currentTarget.checked)
              }}
            />
            {text("understand")}
          </label>
          <Button variant="danger" type="submit" disabled={!confirmed || mutation.isPending}>
            {text(command)}
          </Button>
        </form>
      )}
      {mutation.isSuccess && <p role={mutation.data?.state === "failed" ? "alert" : "status"}>{message || text("completed")}</p>}
      <Button className="mt-3" variant="secondary" disabled={mutation.isPending} onClick={() => navigate({ search: "" }, { replace: true })}>
        {mutation.isSuccess ? text("close") : t("plugins.installer.cancel")}
      </Button>
    </Surface>
  )
}
