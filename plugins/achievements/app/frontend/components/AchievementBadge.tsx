import { useId, type ComponentType } from "react"
import type { AchievementScope } from "../api/achievements"
import "./AchievementHonors.css"

export type AchievementBadgeSize = "sm" | "md" | "lg"
export type AchievementBadgeState = "unlocked" | "locked" | "hidden"
type EmblemProps = { relief: string; incised: string }
type Emblem = ComponentType<EmblemProps>

const Torch: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="M50 15c13 12 14 24 1 35 2-9-7-11-2-24-12 9-13 18-4 25H35l4 9h7v21h-8v6h24v-6h-8V60h7l4-9H55c14-18 7-29-5-36Z" />
    <path className={incised} d="M42 55h16M46 64h8M46 72h8" />
  </>
)
const Eye: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="M16 50c17-21 51-21 68 0-17 21-51 21-68 0Zm12 0c11 12 33 12 44 0-11-12-33-12-44 0Z" />
    <circle fill={relief} cx="50" cy="50" r="11" />
    <circle className={incised} cx="50" cy="50" r="5" />
  </>
)
const TenThousand: Emblem = ({ relief, incised }) => (
  <>
    <text fill={relief} x="50" y="63" textAnchor="middle" fontFamily="Georgia,serif" fontSize="31" fontWeight="700">
      X
    </text>
    <path className={incised} d="M36 31h28" />
  </>
)
const Arch: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} fillRule="evenodd" d="M21 76h58v8H21v-8Zm5-43h48v43H63V59c0-18-26-18-26 0v17H26V33Zm-4-9h56v9H22v-9Z" />
    <path className={incised} d="M31 40h38M31 47h38" />
  </>
)
const Phoenix: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="M50 18c8 10 18 14 29 10-3 14-11 24-24 28 8 5 13 13 14 24l-14-9-5 15-6-15-14 9c1-11 6-19 15-24-14-4-22-14-25-28 12 4 22 0 30-10Z" />
    <path className={incised} d="M50 27v35M31 36l19 20 19-20M37 72l13-10 13 10" />
  </>
)
const Star: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="m50 13 7 25 18-17-12 23 25 6-25 6 12 23-18-17-7 25-7-25-18 17 12-23-25-6 25-6-12-23 18 17 7-25Z" />
    <circle className={incised} cx="50" cy="50" r="10" />
  </>
)
const Key: Emblem = ({ relief, incised }) => (
  <>
    <path
      fill={relief}
      fillRule="evenodd"
      d="M37 18a20 20 0 1 0 12 36l29 29 8-8-8-8 7-7-8-8-7 7-13-13A20 20 0 0 0 37 18Zm0 10a10 10 0 1 0 0 20 10 10 0 0 0 0-20Z"
    />
    <circle className={incised} cx="37" cy="38" r="5" />
  </>
)
const Gear: Emblem = ({ relief, incised }) => (
  <>
    <path
      fill={relief}
      fillRule="evenodd"
      d="m45 12 11 1 2 9 7 3 8-5 8 8-5 8 3 7 9 2-1 11-9 2-3 7 5 8-8 8-8-5-7 3-2 9-11-1-2-9-7-3-8 5-8-8 5-8-3-7-9-2 1-11 9-2 3-7-5-8 8-8 8 5 7-3 2-9Zm5 22a16 16 0 1 0 0 32 16 16 0 0 0 0-32Z"
    />
    <circle className={incised} cx="50" cy="50" r="7" />
  </>
)
const Scroll: Emblem = ({ relief, incised }) => (
  <>
    <path
      fill={relief}
      d="M28 24h45v16c9 0 12 5 10 12-1 5-6 8-13 8v17H27V60c-8 0-12-5-10-12 1-6 5-8 11-8V24Zm0 9v12h-2c-4 0-4 7 1 7h10V33h-9Zm9 0v35h33V52h3c4 0 4-7-1-7h-9V33H37Z"
    />
    <path className={incised} d="M43 43h14M43 51h14M43 59h10" />
  </>
)
const Hundred: Emblem = ({ relief, incised }) => (
  <>
    <text fill={relief} x="50" y="64" textAnchor="middle" fontFamily="Georgia,serif" fontSize="39" fontWeight="700">
      C
    </text>
    <path className={incised} d="M37 37c7-7 18-7 26 0" />
  </>
)
const Thousand: Emblem = ({ relief, incised }) => (
  <>
    <text fill={relief} x="50" y="64" textAnchor="middle" fontFamily="Georgia,serif" fontSize="39" fontWeight="700">
      M
    </text>
    <path className={incised} d="M32 69h36" />
  </>
)
const Temple: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="m50 17 34 19v7H16v-7l34-19ZM20 76h60v9H20v-9Zm6-29h9v29h-9V47Zm20 0h9v29h-9V47Zm20 0h9v29h-9V47Z" />
    <path className={incised} d="M29 38h42M50 24v9" />
  </>
)
const Sundial: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="M19 69h62v10H19V69Zm8-7a23 23 0 0 1 46 0H27Zm21-31h7v31h-7V31Zm5 28 17-18-11 21-6-3Z" />
    <path className={incised} d="M33 60v-7M40 60l-2-10M61 60l3-9M68 60v-7" />
  </>
)
const Hourglass: Emblem = ({ relief, incised }) => (
  <>
    <path
      fill={relief}
      d="M27 18h46v9h-5c0 12-5 19-12 23 7 4 12 11 12 23h5v9H27v-9h5c0-12 5-19 12-23-7-4-12-11-12-23h-5v-9Zm15 9c0 10 3 14 8 17 5-3 8-7 8-17H42Zm8 29c-5 3-8 7-8 17h16c0-10-3-14-8-17Z"
    />
    <path className={incised} d="M39 34h22M39 67h22" />
  </>
)
const Fork: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="M43 84V62c0-10-6-15-14-22L17 29l8-9 13 12c5 5 9 9 12 14 3-5 7-9 12-14l13-12 8 9-12 11c-8 7-14 12-14 22v22H43Z" />
    <path className={incised} d="M50 78V57M29 31l16 15M71 31 55 46" />
  </>
)
const Shields: Emblem = ({ relief, incised }) => (
  <>
    <path fill={relief} d="m29 27 19-5v25c0 14-7 22-19 28-12-6-17-14-17-28V27l17 5v-5Zm42 0-19-5v25c0 14 7 22 19 28 12-6 17-14 17-28V27l-17 5v-5Z" />
    <path className={incised} d="M29 34v31M20 47h18M71 34v31M62 47h18" />
  </>
)

export const ACHIEVEMENT_GLYPHS = [
  "torch",
  "eye",
  "x",
  "arch",
  "phoenix",
  "star",
  "key",
  "gear",
  "scroll",
  "c",
  "m",
  "temple",
  "sundial",
  "hourglass",
  "fork",
  "shields"
] as const
const EMBLEMS: Record<string, Emblem> = {
  torch: Torch,
  eye: Eye,
  x: TenThousand,
  arch: Arch,
  phoenix: Phoenix,
  star: Star,
  key: Key,
  gear: Gear,
  scroll: Scroll,
  c: Hundred,
  m: Thousand,
  temple: Temple,
  eagle: Temple,
  sundial: Sundial,
  clock: Sundial,
  hourglass: Hourglass,
  sun: Hourglass,
  fork: Fork,
  branch: Fork,
  shields: Shields,
  plug: Shields
}
const SIZE_CLASSES: Record<AchievementBadgeSize, string> = { sm: "h-10 w-10", md: "h-14 w-14", lg: "h-20 w-20" }
const METALS: Record<string, { base: string; light: string; shade: string }> = {
  common: { base: "#a76c32", light: "#e4ae69", shade: "#573013" },
  bronze: { base: "#a76c32", light: "#e4ae69", shade: "#573013" },
  uncommon: { base: "#8b8c87", light: "#ecece5", shade: "#484945" },
  silver: { base: "#8b8c87", light: "#ecece5", shade: "#484945" },
  rare: { base: "#c58c1b", light: "#ffe08a", shade: "#6d4308" },
  epic: { base: "#c58c1b", light: "#ffe08a", shade: "#6d4308" },
  gold: { base: "#c58c1b", light: "#ffe08a", shade: "#6d4308" },
  legendary: { base: "#8f2639", light: "#e7a572", shade: "#48101e" },
  imperial: { base: "#8f2639", light: "#e7a572", shade: "#48101e" }
}
type Props = {
  size?: AchievementBadgeSize
  state?: AchievementBadgeState
  rarity?: string
  glyph?: string
  category?: string
  scope?: AchievementScope
  className?: string
}

export function AchievementBadge({ size = "md", state = "unlocked", rarity = "common", glyph, category, scope, className = "" }: Props) {
  const rawId = useId().replace(/:/g, "")
  const ids = {
    face: `honor-face-${rawId}`,
    relief: `honor-relief-${rawId}`,
    shadow: `honor-shadow-${rawId}`,
    clip: `honor-clip-${rawId}`,
    glare: `honor-glare-${rawId}`
  }
  const metal = METALS[rarity] ?? METALS.common
  const Emblem = glyph ? EMBLEMS[glyph] : undefined
  const concealed = state === "hidden"
  return (
    <span
      aria-hidden="true"
      className={`achievement-honor inline-flex shrink-0 ${SIZE_CLASSES[size]} ${className}`}
      data-category={category}
      data-glyph={concealed ? undefined : glyph}
      data-rarity={rarity}
      data-scope={scope}
      data-state={state}
      data-testid="achievement-badge"
    >
      <svg className="h-full w-full overflow-visible" viewBox="0 0 100 100">
        <defs>
          <linearGradient id={ids.face} x1="0" y1="0" x2="1" y2="1">
            <stop stopColor={metal.light} />
            <stop offset=".28" stopColor={metal.base} />
            <stop offset=".72" stopColor={metal.base} />
            <stop offset="1" stopColor={metal.shade} />
          </linearGradient>
          <linearGradient id={ids.relief} x1="0" y1="0" x2="1" y2="1">
            <stop stopColor={metal.light} />
            <stop offset=".38" stopColor={metal.base} />
            <stop offset="1" stopColor={metal.shade} />
          </linearGradient>
          <linearGradient id={ids.glare}>
            <stop stopColor="#fff" stopOpacity="0" />
            <stop offset=".5" stopColor="#fff" stopOpacity=".7" />
            <stop offset="1" stopColor="#fff" stopOpacity="0" />
          </linearGradient>
          <filter id={ids.shadow} x="-30%" y="-30%" width="160%" height="160%">
            <feDropShadow dx="1.5" dy="2" stdDeviation="1" floodColor={metal.shade} floodOpacity=".85" />
            <feDropShadow dx="-1" dy="-1" stdDeviation=".45" floodColor={metal.light} floodOpacity=".8" />
          </filter>
          <clipPath id={ids.clip}>
            <circle cx="50" cy="50" r="43" />
          </clipPath>
        </defs>
        <circle className="achievement-honor__edge" cx="50" cy="50" r="48" fill={metal.base} />
        <circle cx="50" cy="50" r="44" fill={`url(#${ids.face})`} stroke={metal.light} strokeOpacity=".62" />
        <circle cx="50" cy="50" r="38" fill="none" stroke={metal.shade} strokeOpacity=".48" strokeWidth="1.5" />
        {concealed ? (
          <>
            <circle cx="50" cy="50" r="20" fill={metal.shade} opacity=".35" />
            <path d="M42 42c1-10 17-11 18 0 0 8-10 8-10 16M50 68v1" fill="none" stroke={metal.light} strokeWidth="7" strokeLinecap="round" />
          </>
        ) : Emblem ? (
          <g clipPath={`url(#${ids.clip})`} filter={`url(#${ids.shadow})`}>
            <Emblem relief={`url(#${ids.relief})`} incised="achievement-honor__incised" />
          </g>
        ) : (
          <g clipPath={`url(#${ids.clip})`} filter={`url(#${ids.shadow})`}>
            <Star relief={`url(#${ids.relief})`} incised="achievement-honor__incised" />
          </g>
        )}
        {state === "locked" ? <path d="M35 51v-8a15 15 0 0 1 30 0v8h5v27H30V51h5Zm8 0h14v-8a7 7 0 0 0-14 0v8Z" fill={metal.shade} opacity=".82" /> : null}
        {state === "unlocked" ? (
          <path className="achievement-honor__glare" clipPath={`url(#${ids.clip})`} d="M-25 0h16l42 100H17Z" fill={`url(#${ids.glare})`} />
        ) : null}
      </svg>
    </span>
  )
}
