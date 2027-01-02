// Carry only the precondition for the selected workflow. Other controls on
// the destination page remain independent operations.
export function actionBinding(command: string, search = window.location.search) {
  const params = new URLSearchParams(search)
  if (params.get("command") !== command) return ""
  const proof = new URLSearchParams({ command })
  for (const field of ["action_account", "action_type", "action_target", "action_revision"]) {
    proof.set(field, params.get(field) ?? "")
  }
  return "?" + proof
}
