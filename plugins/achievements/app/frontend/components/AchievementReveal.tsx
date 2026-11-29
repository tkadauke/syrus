import { useEffect, useId, useRef, useState, type RefObject } from "react"
import { Button } from "@app/components/Button"
import { Modal } from "@app/components/Modal"
import { Text } from "@app/components/ui"
import { reportHandledError } from "@app/lib/handledErrorReporting"
import { useT } from "@app/hooks/useT"
import type { AchievementUnlock } from "../api/achievements"
import { AchievementBadge } from "./AchievementBadge"

export type AckStatus = "idle" | "saving" | "done" | "failed"
const CEREMONY_MODAL_CLASSES =
  "relative w-full max-w-xl overflow-hidden rounded-[var(--radius-panel)] border border-brand/40 bg-surface px-6 py-8 text-center shadow-[var(--shadow-panel)] sm:px-10"
const CEREMONY_RULE_CLASSES =
  "achievement-reveal__inscription flex items-center gap-3 uppercase tracking-[.24em] before:h-px before:flex-1 before:bg-brand/50 after:h-px after:flex-1 after:bg-brand/50"
const CEREMONY_RAYS_CLASSES =
  "achievement-reveal__rays pointer-events-none absolute left-1/2 top-1/2 -z-10 h-[44rem] w-[44rem] -translate-x-1/2 -translate-y-1/2 opacity-50"
const CEREMONY_SEAL_CLASSES =
  "achievement-reveal__seal mx-auto mt-5 grid h-10 w-10 rotate-[-5deg] place-items-center rounded-[48%_52%_46%_54%] bg-brand font-serif text-[10px] font-bold text-on-brand shadow-md"
const CEREMONY_PILL_CLASSES = "rounded-full border border-border bg-surface-raised px-2 py-1 text-[10px] font-bold uppercase tracking-wider"
const METAL_KEYS: Record<string, string> = {
  common: "bronze",
  bronze: "bronze",
  uncommon: "silver",
  silver: "silver",
  rare: "gold",
  epic: "gold",
  gold: "gold",
  legendary: "imperial",
  imperial: "imperial"
}

// Deterministic presentation order: oldest unlock first, id as the tie-break.
export function sortReveals(reveals: AchievementUnlock[]): AchievementUnlock[] {
  return [...reveals].sort((a, b) => a.unlocked_at.localeCompare(b.unlocked_at) || a.id - b.id)
}

export function useDocumentVisible() {
  const [visible, setVisible] = useState(() => typeof document === "undefined" || document.visibilityState !== "hidden")
  useEffect(() => {
    const update = () => setVisible(document.visibilityState !== "hidden")
    document.addEventListener("visibilitychange", update)
    return () => document.removeEventListener("visibilitychange", update)
  }, [])
  return visible
}

export function usePrefersReducedMotion() {
  const query = "(prefers-reduced-motion: reduce)"
  const [reduced, setReduced] = useState(() => typeof window !== "undefined" && typeof window.matchMedia === "function" && window.matchMedia(query).matches)
  useEffect(() => {
    if (typeof window.matchMedia !== "function") return
    const media = window.matchMedia(query)
    const update = () => setReduced(media.matches)
    media.addEventListener?.("change", update)
    return () => media.removeEventListener?.("change", update)
  }, [])
  return reduced
}

type Props = {
  unlock: AchievementUnlock
  position: number
  total: number
  ackStatus: AckStatus
  onPresented: (unlock: AchievementUnlock) => void
  onRetry: (unlock: AchievementUnlock) => void
  onContinue: (unlock: AchievementUnlock) => void
  motion?: MotionPreference
}

// "system" follows prefers-reduced-motion (production). The workbench forces
// either side to review both without changing OS settings.
export type MotionPreference = "system" | "reduced" | "full"

export function resolveReducedMotion(preference: MotionPreference, system: boolean) {
  return preference === "system" ? system : preference === "reduced"
}

// One reveal, as a modal dialog. Neutral placeholder art (a plain ring) stands in
// for the final badge. It never plays sound. The reveal counts as "presented"
// once it is mounted while the tab is visible -- only then is `onPresented`
// called, so the caller acknowledges what the user could actually see.
export function AchievementReveal({ unlock, position, total, ackStatus, onPresented, onRetry, onContinue, motion = "system" }: Props) {
  const titleId = useId()
  const descriptionId = useId()
  const visible = useDocumentVisible()
  const reducedMotion = resolveReducedMotion(motion, usePrefersReducedMotion())
  const [entered, setEntered] = useState(reducedMotion)
  const continueRef = useRef<HTMLButtonElement>(null)
  const presentedRef = useRef<number | null>(null)

  useEffect(() => {
    if (reducedMotion) return setEntered(true)
    const frame = requestAnimationFrame(() => setEntered(true))
    return () => cancelAnimationFrame(frame)
  }, [reducedMotion, unlock.id])

  useEffect(() => {
    if (!visible || presentedRef.current === unlock.id) return
    presentedRef.current = unlock.id
    onPresented(unlock)
  }, [visible, unlock, onPresented])

  return (
    <Modal
      open
      onClose={() => onContinue(unlock)}
      labelledBy={titleId}
      initialFocusRef={continueRef}
      className={`${CEREMONY_MODAL_CLASSES} ${revealMotionClasses(reducedMotion, entered)}`}
    >
      <AchievementRevealContent
        ackStatus={ackStatus}
        continueRef={continueRef}
        descriptionId={descriptionId}
        onContinue={onContinue}
        onRetry={onRetry}
        position={position}
        reducedMotion={reducedMotion}
        titleId={titleId}
        total={total}
        unlock={unlock}
      />
    </Modal>
  )
}

export function revealMotionClasses(reducedMotion: boolean, entered: boolean) {
  const motion = reducedMotion ? "" : "transition duration-500 ease-out"
  const state = entered ? "scale-100 opacity-100" : reducedMotion ? "" : "scale-95 opacity-0"
  return `${motion} ${state}`
}

type ContentProps = {
  unlock: AchievementUnlock
  position: number
  total: number
  ackStatus: AckStatus
  reducedMotion: boolean
  titleId: string
  descriptionId: string
  continueRef?: RefObject<HTMLButtonElement>
  onRetry: (unlock: AchievementUnlock) => void
  onContinue: (unlock: AchievementUnlock) => void
}

// The reveal's body, shared by the production dialog and the development
// workbench so the workbench previews the real markup, not an imitation.
export function AchievementRevealContent({
  unlock,
  position,
  total,
  ackStatus,
  reducedMotion,
  titleId,
  descriptionId,
  continueRef,
  onRetry,
  onContinue
}: ContentProps) {
  const { t } = useT("achievements")
  const title = unlock.presentation.title_key ? t(unlock.presentation.title_key) : unlock.key
  const description = unlock.presentation.description_key ? t(unlock.presentation.description_key) : null
  const inscription = unlock.presentation.inscription_key ? t(unlock.presentation.inscription_key) : null

  return (
    <div
      className={`relative ${reducedMotion ? "achievement-reveal--reduced" : "achievement-reveal--full"}`}
      data-testid="achievement-reveal"
      data-reduced-motion={reducedMotion ? "true" : "false"}
    >
      <div className={CEREMONY_RAYS_CLASSES} />
      <div className="achievement-reveal__dust pointer-events-none absolute -inset-16 -z-10" />
      <Text as="p" tone="muted" variant="caption" className={CEREMONY_RULE_CLASSES}>
        {t("reveal_ceremony")}
      </Text>
      <div className="achievement-reveal__medal mx-auto my-5 w-fit">
        <AchievementBadge
          category={unlock.category}
          glyph={unlock.presentation.glyph}
          rarity={unlock.rarity}
          scope={unlock.scope}
          size="lg"
          className="!h-36 !w-36 sm:!h-44 sm:!w-44"
        />
      </div>
      <h2 className="achievement-reveal__title mt-1 font-serif text-3xl font-semibold text-text-primary sm:text-4xl" id={titleId}>
        {title}
      </h2>
      {inscription ? <p className="achievement-reveal__inscription mt-1 font-serif text-sm italic text-brand">{inscription}</p> : null}
      {description ? (
        <p className="achievement-reveal__copy mx-auto mt-3 max-w-sm text-sm text-text-secondary" id={descriptionId}>
          {description}
        </p>
      ) : null}
      <div className="achievement-reveal__copy mt-4 flex justify-center gap-2">
        <span className={CEREMONY_PILL_CLASSES}>{t(`tier_${METAL_KEYS[unlock.rarity] ?? "bronze"}`)}</span>
        <span className={CEREMONY_PILL_CLASSES}>{t(unlock.scope === "instance" ? "scope_instance" : "scope_user")}</span>
      </div>
      <div className={CEREMONY_SEAL_CLASSES}>{t("reveal_seal")}</div>
      <div aria-live="polite" className="mt-3 min-h-5 text-xs text-text-secondary" role="status">
        {total > 1 ? <span>{t("reveal_position", { position, total })}</span> : null}
      </div>
      {ackStatus === "failed" ? (
        <div className="mt-2 flex items-center justify-center gap-2 text-xs text-danger" role="alert">
          <span>{t("reveal_ack_failed")}</span>
          <Button onClick={() => onRetry(unlock)} size="sm" variant="secondary">
            {t("reveal_retry")}
          </Button>
        </div>
      ) : null}
      <div className="mt-4">
        <Button onClick={() => onContinue(unlock)} ref={continueRef} variant="primary">
          {position < total ? t("reveal_next") : t("reveal_continue")}
        </Button>
      </div>
    </div>
  )
}

type QueueProps = {
  reveals: AchievementUnlock[]
  acknowledge: (unlock: AchievementUnlock) => Promise<unknown>
  onFinished?: () => void
  motion?: MotionPreference
}

// Presents `reveals` one at a time in a stable order. A reveal is acknowledged
// only after it has been presented; a failed acknowledgment can be retried and
// never traps the user -- the reveal simply stays pending server-side and
// returns next time. Unmounting before presentation acknowledges nothing.
export function AchievementRevealQueue({ reveals, acknowledge, onFinished, motion }: QueueProps) {
  const [dismissed, setDismissed] = useState<Set<number>>(new Set())
  const [status, setStatus] = useState<Record<number, AckStatus>>({})
  const statusRef = useRef<Record<number, AckStatus>>({})
  const acknowledgeRef = useRef(acknowledge)
  acknowledgeRef.current = acknowledge
  const mounted = useRef(true)
  useEffect(() => {
    mounted.current = true
    return () => {
      mounted.current = false
    }
  }, [])

  function setAck(id: number, value: AckStatus) {
    statusRef.current = { ...statusRef.current, [id]: value }
    if (mounted.current) setStatus(statusRef.current)
  }

  const [ordered, setOrdered] = useState<AchievementUnlock[]>([])
  useEffect(() => {
    setOrdered((current) => {
      const known = new Set(current.map((unlock) => unlock.id))
      const additions = sortReveals(reveals.filter((unlock) => !known.has(unlock.id)))
      return additions.length === 0 ? current : [...current, ...additions]
    })
  }, [reveals])

  const queue = ordered.filter((unlock) => !dismissed.has(unlock.id))
  const current = queue[0]

  const finishedRef = useRef(false)
  useEffect(() => {
    if (ordered.length > 0 && !current && !finishedRef.current) {
      finishedRef.current = true
      onFinished?.()
    }
    if (current) finishedRef.current = false
  }, [ordered.length, current, onFinished])

  async function ack(unlock: AchievementUnlock) {
    const existing = statusRef.current[unlock.id]
    if (existing === "saving" || existing === "done") return
    setAck(unlock.id, "saving")
    try {
      await acknowledgeRef.current(unlock)
      setAck(unlock.id, "done")
    } catch (error) {
      reportHandledError(error, { surface: "achievements", operation: "acknowledge_reveal", stage: "acknowledge", recoverability: "retryable" })
      setAck(unlock.id, "failed")
    }
  }

  if (!current) return null

  const total = ordered.length
  return (
    <AchievementReveal
      ackStatus={status[current.id] ?? "idle"}
      key={current.id}
      motion={motion}
      onContinue={(unlock) => setDismissed((previous) => new Set(previous).add(unlock.id))}
      onPresented={ack}
      onRetry={ack}
      position={ordered.indexOf(current) + 1}
      total={total}
      unlock={current}
    />
  )
}
