// Pass the source identity with the form so a later save cannot overwrite a
// newer revision, or copy a schedule that has since been archived.
export function withActionSource<T>(values: T, search: string) {
  const params = new URLSearchParams(search)
  const revision = params.get("revision")
  const duplicate = params.get("duplicate")
  const follow_up = params.has("follow_up")
  if (!revision && !follow_up && !duplicate) return values
  return { ...values, action_source: { account: Number(params.get("account")), revision, duplicate, follow_up } }
}
