export type Setting = { id: string; label: string; aliases?: string[] }
export type SettingsPage = Setting & { scope: "admin" | "user"; to: string; fields?: (Setting & { to?: string })[] }
export type SettingsHit = Setting & { to: string; parent?: string; alias?: string; rank: number }

export function searchSettings(pages: SettingsPage[], scope: SettingsPage["scope"], query: string) {
  const needle = query.trim().toLocaleLowerCase()
  const hits: SettingsHit[] = []
  if (!needle) return hits

  function match(item: Setting, to: string, parent?: string) {
    const label = item.label.toLocaleLowerCase()
    const index = label.indexOf(needle)
    const alias = index < 0 ? item.aliases?.find((value) => value.toLocaleLowerCase().includes(needle)) : undefined
    if (index < 0 && !alias) return
    const rank = alias ? 3 : label === needle ? 0 : index === 0 ? 1 : 2
    hits.push({ id: item.id, label: item.label, to, parent, alias, rank })
  }

  for (const page of pages) {
    if (page.scope !== scope) continue
    match(page, page.to)
    for (const field of page.fields ?? []) match(field, `${field.to ?? page.to}#${field.id}`, page.label)
  }
  return hits.sort((a, b) => a.rank - b.rank)
}
