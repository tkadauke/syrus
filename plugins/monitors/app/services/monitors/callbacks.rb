module Monitors
  # The plugin's control-plane tick (tick_interval in lib/monitors.rb).
  class Callbacks
    include Syrus::Plugin::Callbacks

    def self.on_tick
      Monitors::SchedulerTickJob.perform_later
    end
  end
end
