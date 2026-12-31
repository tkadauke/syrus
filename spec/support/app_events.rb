# App events are UI hints, and sending them -- the Job rollup, chat status,
# the per-user sequence number -- took about a tenth of the suite's time,
# while few examples read one. Examples run with them silenced
# (AppEvents.silenced?); one that checks what a change broadcasts, or relies
# on a broadcast arriving, asks for them with :app_events.
require_relative "spec_world"

SpecWorld.part(:app_events, leave: proc { AppEvents.silenced = false }) do |metadata|
  AppEvents.silenced = !metadata[:app_events]
end
