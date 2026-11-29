type LiveActivityHandler = { postMessage: (message: { action: "start"; job_id: number }) => void }

function handler(): LiveActivityHandler | undefined {
  return (window as typeof window & { webkit?: { messageHandlers?: { syrusLiveActivity?: LiveActivityHandler } } }).webkit?.messageHandlers
    ?.syrusLiveActivity
}

export function supportsLiveActivities() {
  return Boolean(handler())
}

export function startLiveActivity(jobId: number) {
  handler()?.postMessage({ action: "start", job_id: jobId })
}
