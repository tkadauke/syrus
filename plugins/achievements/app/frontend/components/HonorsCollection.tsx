import { useMutation, useQueryClient } from "@tanstack/react-query"
import { useState } from "react"
import { Link, useLocation } from "react-router-dom"
import { Notice, Section, Text } from "@app/components/ui"
import { errorMessage } from "@app/lib/errorMessage"
import { routePrefix } from "@app/lib/routing"
import { useT } from "@app/hooks/useT"
import {
  acknowledgeAchievement,
  achievementsQueryKey,
  replayAchievement,
  type AchievementUnlock,
  type LockedAchievement,
  type ProfileAchievementUnlock
} from "../api/achievements"
import { LockedCard, UnlockedCard } from "./AchievementCards"
import { AchievementRevealQueue } from "./AchievementReveal"

export function HonorsCollection({
  title,
  achievements,
  locked = [],
  controls,
  empty,
  sectionId,
  showAnnalsLink = false
}: {
  title: string
  achievements: ProfileAchievementUnlock[]
  locked?: LockedAchievement[]
  controls: boolean
  empty: string
  sectionId: "honors" | "annals"
  showAnnalsLink?: boolean
}) {
  const { t } = useT("achievements")
  const queryClient = useQueryClient()
  const prefix = routePrefix(useLocation().pathname)
  const [replaying, setReplaying] = useState<AchievementUnlock[]>([])
  const [replayKey, setReplayKey] = useState(0)
  const refresh = () => queryClient.invalidateQueries({ queryKey: achievementsQueryKey })
  const acknowledge = useMutation({ mutationFn: acknowledgeAchievement, onSuccess: refresh })
  const replay = useMutation({
    mutationFn: replayAchievement,
    onSuccess: (response) => {
      setReplaying([response.achievement])
      setReplayKey((key) => key + 1)
      void refresh()
    }
  })
  const busy = acknowledge.isPending || replay.isPending
  const failure = acknowledge.error || replay.error

  return (
    <Section.Root aria-labelledby={`${sectionId}-heading`} id={sectionId}>
      <Section.Header>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <Section.Title id={`${sectionId}-heading`}>{title}</Section.Title>
          {showAnnalsLink ? (
            <Link className="text-sm font-medium text-brand hover:underline" to={`${prefix}/instance#annals`}>
              {t("open_annals")}
            </Link>
          ) : null}
        </div>
      </Section.Header>
      <Section.Body>
        {failure ? <Notice tone="danger">{errorMessage(failure, t("action_failed"))}</Notice> : null}
        {achievements.length === 0 && locked.length === 0 ? <Text muted>{empty}</Text> : null}
        <ul className="grid gap-3 sm:grid-cols-2">
          {achievements.map((unlock) => (
            <UnlockedCard
              busy={busy}
              controls={controls}
              key={unlock.id}
              onAcknowledge={() => acknowledge.mutate(unlock.id)}
              onReplay={() => replay.mutate(unlock.id)}
              unlock={unlock}
            />
          ))}
          {locked.map((entry, index) => (
            <LockedCard key={entry.hidden ? `hidden-${index}` : entry.key} locked={entry} />
          ))}
        </ul>
      </Section.Body>
      <AchievementRevealQueue
        acknowledge={async (unlock) => {
          await acknowledgeAchievement(unlock.id)
          void refresh()
        }}
        key={replayKey}
        onFinished={() => setReplaying([])}
        reveals={replaying}
      />
    </Section.Root>
  )
}
