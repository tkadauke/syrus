export function graphLink(id: number, version?: number) {
  return `?work=1&source=1&graph=${id}${version !== undefined ? "&version=" + version : ""}#graph`
}
