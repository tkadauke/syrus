import type { SupportedLocale } from "./index"

export const PUBLIC_LOCALE_STORAGE_KEY = "syrus.public_locale"
export const PUBLIC_LOCALE_TEACHING_KEY = "syrus.public_locale_teaching"

export type PublicLocalePreference = { locale: SupportedLocale; pending: boolean }

const supported = new Set<SupportedLocale>(["en", "de", "la"])
let volatilePendingLocale: SupportedLocale | undefined

export function supportedLocale(value: unknown): SupportedLocale | null {
  if (typeof value !== "string") return null
  const normalized = value.trim().toLowerCase().replaceAll("_", "-")
  const full = normalized as SupportedLocale
  if (supported.has(full)) return full
  const base = normalized.split("-")[0] as SupportedLocale
  return supported.has(base) ? base : null
}

export function detectBrowserLocale(languages: readonly string[] | undefined = browserLanguages()): SupportedLocale {
  for (const language of languages ?? []) {
    const locale = supportedLocale(language)
    if (locale) return locale
  }
  return "en"
}

export function readPublicLocale(): PublicLocalePreference | null {
  try {
    const parsed = JSON.parse(window.localStorage.getItem(PUBLIC_LOCALE_STORAGE_KEY) ?? "null") as unknown
    if (!parsed || typeof parsed !== "object") return null
    const record = parsed as Record<string, unknown>
    const locale = supportedLocale(record.locale)
    return locale && typeof record.pending === "boolean" ? { locale, pending: record.pending } : null
  } catch {
    // handled-error-expected: unavailable or malformed storage means there is no usable public preference.
    return null
  }
}

export function writePublicLocale(preference: PublicLocalePreference) {
  try {
    window.localStorage.setItem(PUBLIC_LOCALE_STORAGE_KEY, JSON.stringify(preference))
    volatilePendingLocale = undefined
  } catch {
    // handled-error-expected: persistence is optional in private or locked-down browser contexts.
    // Keep an explicit selection long enough to reconcile it during
    // authentication even when this browser does not expose local storage.
    volatilePendingLocale = preference.pending ? preference.locale : undefined
  }
}

export function pendingPublicLocale() {
  const preference = readPublicLocale()
  return preference?.pending ? preference.locale : volatilePendingLocale
}

export function markPublicLocaleReconciled(locale: SupportedLocale) {
  writePublicLocale({ locale, pending: false })
}

export function teachingDismissed() {
  try {
    return window.localStorage.getItem(PUBLIC_LOCALE_TEACHING_KEY) === "dismissed"
  } catch {
    // handled-error-expected: unavailable storage means the helper has not been durably dismissed.
    return false
  }
}

export function dismissTeaching() {
  try {
    window.localStorage.setItem(PUBLIC_LOCALE_TEACHING_KEY, "dismissed")
  } catch {
    // handled-error-expected: dismissal remains effective in the mounted component when storage is unavailable.
    // The dismissal remains effective for this mounted component.
  }
}

function browserLanguages(): readonly string[] {
  try {
    if (Array.isArray(navigator.languages) && navigator.languages.length > 0) return navigator.languages
    return navigator.language ? [navigator.language] : []
  } catch {
    // handled-error-expected: inaccessible browser preference APIs deterministically fall back to English.
    return []
  }
}
