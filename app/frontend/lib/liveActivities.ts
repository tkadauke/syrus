function handler() {
  return window.webkit?.messageHandlers?.syrusLiveActivity
}

export function supportsLiveActivities() {
  return Boolean(handler())
}

export function startLiveActivity(jobId: number) {
  handler()?.postMessage({ action: "start", job_id: jobId })
}
