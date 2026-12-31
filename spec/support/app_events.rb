# App events are UI hints, and sending them -- the Job rollup, chat status,
# the per-user sequence number -- took about a tenth of the suite's time,
# while few examples read one. Examples run with them silenced
# (AppEvents.silenced?); one that checks what a change broadcasts, or relies
# on a broadcast arriving, asks for them with :app_events.
#
# An example that reads them without saying so gets them as well: once it
# looks at what the test pub/sub adapter received or subscribes to ActionCable's
# broadcast instrumentation, or while it holds a double on ActionCable.server
# or AppEvents, nothing is silenced. Without that, a spec
# that checks what a change broadcasts would fail for want of a tag, and one
# that checks a change broadcasts nothing would pass whatever the code did.
require_relative "spec_world"

module SpecAppEventReaders
  # The test adapter's record of what was broadcast. A helper reads it before
  # the change it watches, to know where that change's broadcasts start.
  module PubsubReads
    def broadcasts(...)
      AppEvents.silenced = false
      super
    end
  end

  # A subscriber to the notification ActionCable sends for every broadcast.
  module BroadcastSubscriptions
    BROADCAST = "broadcast.action_cable"

    def subscribe(pattern = nil, callable = nil, monotonic: false, &block)
      AppEvents.silenced = false if pattern == BROADCAST || (pattern.is_a?(Regexp) && pattern.match?(BROADCAST))
      super
    end
  end

  module DoubleAware
    def silenced?
      super && !SpecAppEventReaders.doubled?
    end
  end

  def self.doubled?
    space = RSpec::Mocks.space
    space.registered?(ActionCable.server) || space.registered?(AppEvents)
  end
end

ActionCable::SubscriptionAdapter::Test.prepend(SpecAppEventReaders::PubsubReads)
ActiveSupport::Notifications::Fanout.prepend(SpecAppEventReaders::BroadcastSubscriptions)
AppEvents.singleton_class.prepend(SpecAppEventReaders::DoubleAware)

SpecWorld.part(:app_events, leave: proc { AppEvents.silenced = false }) do |metadata|
  AppEvents.silenced = !metadata[:app_events]
end
