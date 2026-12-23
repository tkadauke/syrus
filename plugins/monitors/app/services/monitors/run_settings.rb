module Monitors
  # Instance settings and limits the runner pool reads.
  module RunSettings
    DEFAULT_POOL_SIZE = 2
    MAX_POOL_SIZE = 32
    # A runner that reports nothing for this long is stalled and interrupted.
    STALL_SECONDS = 5.minutes
    # A run no worker picks up within this long is interrupted.
    QUEUE_DEADLINE = 10.minutes
    # Delay before a run that has to wait for a free slot or a capable worker
    # is offered again.
    REQUEUE_DELAY = 15.seconds

    # Runs one worker executes at once.
    def self.pool_size
      configured = Syrus::Host::PluginRecords.find_by_name("monitors")&.config.to_h.dig("settings", "runner_pool_size").to_i
      configured.positive? ? [ configured, MAX_POOL_SIZE ].min : DEFAULT_POOL_SIZE
    end
  end
end
