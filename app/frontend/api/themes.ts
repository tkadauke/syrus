import { deleteJson, getJson, patchJson, postJson } from "./client"

export type ThemeTokens = Record<string, string>

export type ColorTheme = {
  action_revision?: string
  id: number
  slug: string
  name: string
  built_in: boolean
  position: number | null
  tokens: {
    light: ThemeTokens
    dark: ThemeTokens
    // Live API responses contain these groups after defaults are applied, but
    // keep them optional for partial theme values used by preview consumers.
    shape?: ThemeTokens
    shadow?: ThemeTokens
    spacing?: ThemeTokens
    density?: ThemeTokens
    typography?: ThemeTokens
  }
}

export type ThemePickerItem = Pick<ColorTheme, "id" | "slug" | "name" | "built_in" | "position"> & { swatch: string }

export type ThemesPayload = {
  themes: ColorTheme[]
}

export type ThemePickerPayload = {
  themes: ThemePickerItem[]
}

export type ThemePayload = {
  theme: ColorTheme
  contrast_warnings?: string[]
}

export type ThemeInput = {
  name?: string
  tokens?: ColorTheme["tokens"]
}

export type DeleteThemePayload = {
  deleted_theme_id: number
  fallback_theme_id: number | null
}

export function fetchThemes() {
  return getJson<ThemesPayload>("/api/v1/app/themes?full=1")
}

export function fetchThemePickerThemes() {
  return getJson<ThemePickerPayload>("/api/v1/app/themes")
}

export function fetchTheme(id: number) {
  return getJson<ThemePayload>(`/api/v1/app/themes/${id}`)
}

export function createTheme(input: ThemeInput) {
  return postJson<ThemePayload>("/api/v1/app/themes", { theme: input })
}

export function updateTheme(id: number, input: ThemeInput, guard?: { account: number; revision: string }) {
  const query = guard ? "?" + new URLSearchParams({ action_account: String(guard.account), action_revision: guard.revision }) : ""
  return patchJson<ThemePayload>(`/api/v1/app/themes/${id}${query}`, { theme: input })
}

export function deleteTheme(id: number) {
  return deleteJson<DeleteThemePayload>(`/api/v1/app/themes/${id}`)
}

export function reorderThemes(ids: number[]) {
  return patchJson<ThemesPayload>("/api/v1/app/themes/reorder", { ids })
}
