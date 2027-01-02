import { useQuery } from "@tanstack/react-query"
import { Button, PanelMessage } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { achievementsQueryKey, fetchInstanceAnnals } from "../api/achievements"
import { HonorsCollection } from "../components/HonorsCollection"

export default function InstanceAnnals() {
  const { t } = useT("achievements")
  const query = useQuery({ queryKey: [...achievementsQueryKey, "annals"], queryFn: fetchInstanceAnnals })
  if (query.isPending) return <PanelMessage>{t("loading")}</PanelMessage>
  if (query.isError)
    return (
      <PanelMessage tone="error">
        {t("load_failed")}{" "}
        <Button onClick={() => query.refetch()} size="sm" variant="secondary">
          {t("reveal_retry")}
        </Button>
      </PanelMessage>
    )
  return (
    <HonorsCollection
      actionRevision={query.data.action_revision}
      achievements={query.data.achievements}
      controls
      empty={t("annals_empty")}
      locked={query.data.locked}
      sectionId="annals"
      title={t("annals_title")}
    />
  )
}
