import { getJson, postJson } from "@app/api/client"

export type AchievementScope = "instance" | "user"

export type AchievementPresentation = {
  title_key?: string
  description_key?: string
  inscription_key?: string
  teaser_key?: string
  glyph?: string
}

export type AchievementEvidenceLink = {
  kind: "job" | "epic"
  id: number
  slug: string
}

export type AchievementUnlock = {
  id: number
  key: string
  version: number
  scope: AchievementScope
  category: string
  rarity: string
  visibility: "visible" | "hidden"
  presentation: AchievementPresentation
  unlocked_at: string
  award_source?: "event" | "historical"
  materialized_at?: string | null
  acknowledged: boolean
  acknowledged_at: string | null
  evidence_link?: AchievementEvidenceLink | null
}

export type ProfileAchievementUnlock = Omit<AchievementUnlock, "acknowledged" | "acknowledged_at"> & {
  acknowledged?: boolean
  acknowledged_at?: string | null
}

export type LockedAchievement =
  | { hidden: true; scope: AchievementScope }
  | { hidden: false; key: string; scope: AchievementScope; category: string; rarity: string; presentation: AchievementPresentation }

export type AchievementsPayload = {
  action_revision?: string
  achievements: AchievementUnlock[]
  locked: LockedAchievement[]
}

export type ProfileAchievementsPayload = {
  action_revision?: string
  achievements: ProfileAchievementUnlock[]
  owner: boolean
}

const BASE = "/api/v1/app/achievements"

export const achievementsQueryKey = ["achievements"] as const

export function fetchAchievements() {
  return getJson<AchievementsPayload>(BASE)
}

export function fetchProfileHonors(profileUserId: number) {
  return getJson<ProfileAchievementsPayload>(`${BASE}/profiles/${profileUserId}`)
}

export function fetchInstanceAnnals() {
  return getJson<AchievementsPayload>(`${BASE}/annals`)
}

export function fetchPendingAchievements(subject?: { type: string; id: number }) {
  const query = subject ? `?subject_type=${encodeURIComponent(subject.type)}&subject_id=${subject.id}` : ""
  return getJson<{ achievements: AchievementUnlock[] }>(`${BASE}/pending${query}`)
}

export function acknowledgeAchievement(id: number, revision?: string) {
  return postJson<{ achievement: AchievementUnlock }>(`${BASE}/${id}/acknowledge`, revision ? { action_revision: revision } : undefined)
}

export function replayAchievement(id: number, revision?: string) {
  return postJson<{ achievement: AchievementUnlock }>(`${BASE}/${id}/replay`, revision ? { action_revision: revision } : undefined)
}

export function resetAchievementAcknowledgments(revision?: string) {
  return postJson<{ reset: number }>(`${BASE}/reset_acknowledgments`, revision ? { action_revision: revision } : undefined)
}
