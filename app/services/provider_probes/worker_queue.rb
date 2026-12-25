module ProviderProbes
  # The queue a worker of a given OS serves, with the same naming runs use.
  module WorkerQueue
    BASE = "runs".freeze

    def self.for(os)
      WorkerCapabilities.queue_names_for(BASE, capabilities: { "os" => [ os.to_s ] }).first
    end

    def self.live?(os)
      queue = self.for(os)
      queue.present? && InstanceVersion.worker_queue_live?(queue)
    end
  end
end
