module Probes
  # A live worker satisfies the capabilities the step needs
  # (RunQueueResolver.live_capable_worker?, the same check the landing
  # capability hold releases on).
  class CapableWorkerLive < Base
    probe_name :capable_worker_live

    def call(queue:, requirements:, workflow: nil, step: nil, **)
      live = RunQueueResolver.live_capable_worker?(queue: queue, requirements: requirements, workflow: workflow, step: step)
      return passed(evidence: { queue: queue.to_s }) if live

      failed(:no_capable_worker, evidence: { queue: queue.to_s, requirements: requirements.to_h })
    end
  end
end
