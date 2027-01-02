// Keep search metadata independent of the lazy-loaded editor and its draft values.
const controls = {
  workflow_trigger_kind: ["conditions.search_workflow"],
  usage: ["usage.provider", "usage.comparator", "usage.percent", "usage.states"],
  day_time: ["day_time.days", "day_time.start", "day_time.end"],
  job_metadata: ["job_metadata.kinds", "job_metadata.priorities", "job_metadata.investigation"],
  repository: ["repository.owners", "repository.search"]
}

export const routingDestinations = Object.entries(controls).flatMap(([condition, fields]) =>
  [`conditions.${condition}`, ...fields].map((field) => ({
    condition,
    id: `routing-${field}`,
    labelKey: `provider_routing.${field}`
  }))
)
