export function actorLabel(actor: { actor_kind?: string; run_id?: number | null }, agent: "chatAgent" | "agentAuthor" = "chatAgent") {
  if (actor.run_id) return "agent"
  if (actor.actor_kind === "api_token") return "apiToken"
  return actor.actor_kind === "agent" ? agent : "human"
}
