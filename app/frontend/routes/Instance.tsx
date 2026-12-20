import { useQuery } from "@tanstack/react-query"
import { fetchBootstrap } from "../api/bootstrap"
import { fetchInstanceUiSlots } from "../api/uiSlots"
import { PluginUiSlot } from "../pluginUiSlots"
import { usePageTitle } from "../hooks/usePageTitle"
import { useT } from "../hooks/useT"
import { Page, Section, Text } from "../components/ui"

export default function InstanceRoute() {
  const { t } = useT("common")
  usePageTitle(t("instance.title"))
  const bootstrap = useQuery({ queryKey: ["bootstrap"], queryFn: fetchBootstrap })
  const slots = useQuery({ queryKey: ["ui-slots", "instance.detail"], queryFn: fetchInstanceUiSlots })
  const app = bootstrap.data?.app

  return (
    <Page.Root aria-label={t("instance.title")} className="space-y-5" gutter="responsive" size="default">
      <Page.Header>
        <Page.Title>{t("instance.title")}</Page.Title>
        <Page.Description>{t("instance.description")}</Page.Description>
      </Page.Header>
      <Section.Root>
        <Section.Header>
          <Section.Title>{t("app_name")}</Section.Title>
        </Section.Header>
        <Section.Body>
          <dl className="grid gap-3 text-sm sm:grid-cols-2">
            <div>
              <dt className="text-text-muted">{t("instance.version")}</dt>
              <dd className="font-medium text-text-primary">{app?.version || t("instance.development")}</dd>
            </div>
            <div>
              <dt className="text-text-muted">{t("instance.revision")}</dt>
              <dd className="break-all font-mono text-text-primary">{app?.revision || t("loading")}</dd>
            </div>
            {app?.built_at ? (
              <div>
                <dt className="text-text-muted">{t("instance.built_at")}</dt>
                <dd className="text-text-primary">{new Date(app.built_at).toLocaleString()}</dd>
              </div>
            ) : null}
          </dl>
          <Text className="mt-4" muted>
            {t("instance.identity_note")}
          </Text>
        </Section.Body>
      </Section.Root>
      <PluginUiSlot panels={slots.data?.panels} />
    </Page.Root>
  )
}
