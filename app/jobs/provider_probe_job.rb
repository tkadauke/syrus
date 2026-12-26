class ProviderProbeJob < ApplicationJob
  queue_as :runs

  def perform(probe_id)
    probe = ProviderProbe.find(probe_id)
    probe.update!(state: "running", started_at: Time.current)
    provider = AgentProviders.for(probe.provider)
    result = provider.probe(ProviderProbes::Request.new(probe:))
    probe.update!(
      state: "completed",
      result_code: result.code,
      provider_error_code: result.provider_error_code,
      details: result.details,
      finished_at: Time.current
    )
  rescue StandardError => error
    probe&.update!(
      state: "completed", result_code: "provider_error", provider_error_code: "probe_exception",
      details: { "error_class" => error.class.name }, finished_at: Time.current
    )
  end

  def self.enqueue(probe)
    queue = WorkerCapabilities.queue_names_for("runs", capabilities: { "os" => [ probe.worker_os ] }).last
    set(queue:).perform_later(probe.id)
  end
end
