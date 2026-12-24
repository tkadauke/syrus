// The small JSONPath subset monitors accept: $ followed by .name, [n] and
// ['name'] segments. Returns { found, value }.
const SEGMENT = /^(?:\.([A-Za-z_][A-Za-z0-9_-]*)|\[(\d+)\]|\['([^']+)'\])/;

export function parsePath(path) {
  if (typeof path !== "string" || !path.startsWith("$")) return null;
  const segments = [];
  let rest = path.slice(1);
  while (rest.length > 0) {
    const match = SEGMENT.exec(rest);
    if (!match) return null;
    segments.push(match[1] ?? match[3] ?? Number(match[2]));
    rest = rest.slice(match[0].length);
  }
  return segments;
}

export function queryPath(document, path) {
  const segments = parsePath(path);
  if (!segments) return { found: false, value: undefined };
  let current = document;
  for (const segment of segments) {
    if (current === null || typeof current !== "object") return { found: false, value: undefined };
    if (typeof segment === "number" ? !Array.isArray(current) || segment >= current.length : Array.isArray(current) || !Object.hasOwn(current, segment)) {
      return { found: false, value: undefined };
    }
    current = current[segment];
  }
  return { found: true, value: current };
}
