import { useActionPublisher } from "@app/pluginSdk"
import { useMutation, useQuery } from "@tanstack/react-query"
import { getJson, patchJson } from "@app/api/client"
import { Button, Notice, Section, Text } from "@app/components/ui"
import { Checkbox } from "@app/components/Checkbox"
import { useT } from "@app/hooks/useT"
import { useState } from "react"

export function CacheSettings({ params }: { params: URLSearchParams }) {
  const { t } = useT("build_cache")
  const id = params.get("target") ?? ""
  const guard = new URLSearchParams({ account: params.get("account") ?? "", revision: params.get("revision") ?? "" })
  const path = `/api/v1/app/repositories/${encodeURIComponent(id)}/build_cache_settings?${guard}`
  const normalize = params.get("normalize")
  const [value, setValue] = useState<boolean | undefined>(normalize === "true" || normalize === "false" ? normalize === "true" : undefined)
  const settings = useQuery({
    queryKey: ["build_cache", "settings", path],
    queryFn: () => getJson<{ basedirs_safe: boolean; repository: string }>(path),
    retry: false,
    enabled: /^[1-9]\d*$/.test(id)
  })
  const save = useMutation({ mutationFn: () => patchJson(path, { basedirs_safe: value }) })
  useActionPublisher(
    settings.isSuccess && !save.isSuccess && !save.isError ? { current: { type: "cache_repository", id, revision: guard.get("revision")! } } : {}
  )
  if (save.isSuccess) return <Notice>{t("commands.saved")}</Notice>
  if (settings.isError || save.isError || !/^[1-9]\d*$/.test(id)) return <Notice tone="danger">{t("commands.stale")}</Notice>
  if (!settings.data) return <Notice>{t("build_cache.loading")}</Notice>
  return (
    <Section.Root>
      <Section.Header>
        <Section.Title>
          {t("commands.settings")} · {settings.data.repository}
        </Section.Title>
      </Section.Header>
      <Text>{t("commands.warning")}</Text>
      <Checkbox label={t("commands.normalize")} checked={value ?? settings.data.basedirs_safe} onChange={(event) => setValue(event.target.checked)} />
      <div className="flex gap-2">
        <Button variant="primary" disabled={save.isPending || value === undefined || value === settings.data.basedirs_safe} onClick={() => save.mutate()}>
          {t("commands.save")}
        </Button>
        <Button variant="secondary" onClick={() => window.location.assign("/admin/build_cache")}>
          {t("commands.close")}
        </Button>
      </div>
    </Section.Root>
  )
}
