import { SectionHeading } from "@app/components/Heading"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { getJson, postJson } from "@app/api/client"
import { Button } from "@app/components/Button"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { useT } from "@app/hooks/useT"

const path = "/api/v1/app/incident_preferences"
type Choices = {
  repositories: { id: number; slug: string }[]
  repository_ids: number[]
  levels: string[]
  channels: string[]
}

export default function NotificationOptions() {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const queryKey = ["incidents", path]
  const { data, isError, isPending } = useQuery({
    queryKey,
    queryFn: ({ signal }) => getJson<Choices>(path, { signal }),
    gcTime: 0,
    retry: false
  })
  const save = useMutation({
    mutationFn: (form: FormData) =>
      postJson<Choices>(path, {
        repository_ids: form.getAll("repository").map(Number),
        levels: form.getAll("level"),
        channels: String(form.get("channels"))
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean)
      }),
    onSuccess: (result) => client.setQueryData(queryKey, result)
  })
  return (
    <section data-setting="incident-title" aria-label={t("alerts.title")}>
      <SectionHeading>{t("alerts.title")}</SectionHeading>
      {isPending && <p role="status">{t("alerts.loading")}</p>}
      {isError && <p role="alert">{t("alerts.loadError")}</p>}
      {save.isError && <p role="alert">{t("alerts.saveError")}</p>}
      {data && !isError && (
        <form
          className="mt-3 space-y-3 text-sm"
          onChange={() => save.reset()}
          onSubmit={(event) => {
            event.preventDefault()
            save.mutate(new FormData(event.currentTarget))
          }}
        >
          <p>{t("alerts.hint")}</p>
          <fieldset data-setting="incident-levels" className="flex flex-wrap gap-3">
            <legend>{t("alerts.levels")}</legend>
            {["L1", "L2", "L3", "L4"].map((level) => (
              <Checkbox key={level} name="level" value={level} defaultChecked={data.levels.includes(level)} label={level} />
            ))}
          </fieldset>
          <fieldset data-setting="incident-repositories" className="max-h-48 space-y-1 overflow-auto break-all">
            <legend>{t("alerts.repositories")}</legend>
            {data.repositories.map(({ id, slug }) => (
              <Checkbox key={id} name="repository" value={id} defaultChecked={data.repository_ids.includes(id)} label={slug} />
            ))}
          </fieldset>
          <label data-setting="incident-channels" className="block">
            {t("alerts.channels")}
            <Input name="channels" defaultValue={data.channels.join(", ")} />
          </label>
          <div className="flex flex-wrap items-center gap-2">
            <Button type="submit" disabled={save.isPending}>
              {t("alerts.save")}
            </Button>
            {save.isSuccess && <span role="status">{t("alerts.saved")}</span>}
          </div>
        </form>
      )}
    </section>
  )
}
