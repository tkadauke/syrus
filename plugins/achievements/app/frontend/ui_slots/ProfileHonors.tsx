import { useQuery } from "@tanstack/react-query"
import { PanelMessage } from "@app/components/ui"
import { useT } from "@app/hooks/useT"
import { achievementsQueryKey, fetchProfileHonors } from "../api/achievements"
import { HonorsCollection } from "../components/HonorsCollection"

export default function ProfileHonors({ profile_user_id, owner }: { profile_user_id: number; owner: boolean }) {
  const { t } = useT("achievements")
  const query = useQuery({ queryKey: [...achievementsQueryKey, "profile", profile_user_id], queryFn: () => fetchProfileHonors(profile_user_id) })
  if (query.isPending) return <PanelMessage>{t("loading")}</PanelMessage>
  if (query.isError) return <PanelMessage tone="error">{t("load_failed")}</PanelMessage>
  return (
    <HonorsCollection
      actionRevision={query.data.action_revision}
      achievements={query.data.achievements}
      controls={owner && query.data.owner}
      empty={t("honors_empty")}
      sectionId="honors"
      showAnnalsLink
      title={t("honors_title")}
    />
  )
}
