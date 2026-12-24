// The runner's own redaction, applied to every outcome field and artifact
// before it leaves the process. It mirrors the server-side Redactor: a value
// is masked when it contains a known secret, when it is a bearer or basic
// token, or when it sits under a key that names a secret. The server redacts
// again, so a secret has to get past both.
export const MASK = "[REDACTED]";
const SECRET_KEY = /(authorization|cookie|password|passwd|secret|token|api[_-]?key)/i;
const BEARER = /\b(Bearer|Basic)\s+[A-Za-z0-9\-._~+/]+=*/g;

export function makeRedactor(secrets = []) {
  const known = [...new Set(secrets.map(String).filter((secret) => secret.length >= 4))].sort((a, b) => b.length - a.length);

  const redactString = (text) => known.reduce((memo, secret) => memo.split(secret).join(MASK), text.replace(BEARER, `$1 ${MASK}`));

  const redact = (value, key = null) => {
    const container = value !== null && typeof value === "object";
    if (key !== null && SECRET_KEY.test(String(key)) && value !== null && value !== undefined && !container) return MASK;
    if (typeof value === "string") return redactString(value);
    if (Array.isArray(value)) return value.map((item) => redact(item, key));
    if (container) return Object.fromEntries(Object.entries(value).map(([name, item]) => [name, redact(item, name)]));
    return value;
  };
  return redact;
}
