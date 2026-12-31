# App events are UI hints, and sending them -- the Job rollup, chat status,
# the per-user sequence number -- took about a tenth of the suite's time,
# while few examples read one. Examples run with them silenced
# (AppEvents.silenced?); one that checks what a change broadcasts, or relies
# on a broadcast arriving, asks for them with :app_events.
#
# An example that reads them without saying so gets them as well: once it
# looks at what the test pub/sub adapter received or subscribes to ActionCable's
# broadcast instrumentation, or while it holds a double on AppEvents or on
# what it sends through (AppUserChannel, ActionCable.server), the harness's
# silence is lifted. Without that, a spec that checks what a change
# broadcasts would fail for want of a tag, and one that checks a change
# broadcasts nothing would pass whatever the code did.
#
# Only the harness's silence is lifted. An example that silences app events
# itself (AppEvents.silenced = true) stays silenced while it reads them: it is
# checking that a silenced change sends nothing.
require_relative "spec_world"

module SpecAppEventReaders
  DEFAULT_SILENCE = :spec_app_events_default_silence
  READ = :spec_app_events_read

  module_function

  def enter(silenced)
    Thread.current[DEFAULT_SILENCE] = silenced
    Thread.current[READ] = nil
  end

  def leave
    Thread.current[DEFAULT_SILENCE] = nil
    Thread.current[READ] = nil
  end

  def read!
    Thread.current[READ] = true
  end

  def default_silence?
    Thread.current[DEFAULT_SILENCE] == true && Thread.current[READ] != true && !doubled?
  end

  def doubled?
    space = RSpec::Mocks.space
    space.registered?(ActionCable.server) || space.registered?(AppEvents) || space.registered?(AppUserChannel)
  end

  # The test adapter's record of what was broadcast. A helper reads it before
  # the change it watches, to know where that change's broadcasts start.
  module PubsubReads
    def broadcasts(...)
      SpecAppEventReaders.read!
      super
    end
  end

  # A subscriber to the notification ActionCable sends for every broadcast.
  module BroadcastSubscriptions
    BROADCAST = "broadcast.action_cable"

    def subscribe(pattern = nil, callable = nil, monotonic: false, &block)
      SpecAppEventReaders.read! if pattern == BROADCAST || (pattern.is_a?(Regexp) && pattern.match?(BROADCAST))
      super
    end
  end

  module DefaultSilence
    def silenced?
      super || SpecAppEventReaders.default_silence?
    end
  end
end

ActionCable::SubscriptionAdapter::Test.prepend(SpecAppEventReaders::PubsubReads)
ActiveSupport::Notifications::Fanout.prepend(SpecAppEventReaders::BroadcastSubscriptions)
AppEvents.singleton_class.prepend(SpecAppEventReaders::DefaultSilence)

SpecWorld.part(:app_events, leave: proc { AppEvents.silenced = false; SpecAppEventReaders.leave }) do |metadata|
  SpecAppEventReaders.enter(!metadata[:app_events])
end
