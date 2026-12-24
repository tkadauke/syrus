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

    DEFAULT_STEP_RESULT_RETENTION_DAYS = 90
    DEFAULT_ARTIFACT_RETENTION_DAYS = 14

    # Days step results are kept before the retention purge deletes them.
    def self.step_result_retention_days = positive_setting("step_result_retention_days", DEFAULT_STEP_RESULT_RETENTION_DAYS)

    # Days artifacts (screenshots, bodies, logs) are kept.
    def self.artifact_retention_days = positive_setting("artifact_retention_days", DEFAULT_ARTIFACT_RETENTION_DAYS)

    def self.positive_setting(key, default)
      configured = Syrus::Host::PluginRecords.find_by_name("monitors")&.config.to_h.dig("settings", key).to_i
      configured.positive? ? configured : default
    end

    # Runs one worker executes at once.
    def self.pool_size
      configured = Syrus::Host::PluginRecords.find_by_name("monitors")&.config.to_h.dig("settings", "runner_pool_size").to_i
      configured.positive? ? [ configured, MAX_POOL_SIZE ].min : DEFAULT_POOL_SIZE
    end
  end
end
