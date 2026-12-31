# The world an example runs in: boundaries stubbed to their test defaults
# (the worker host, the landing validation gate, registry reachability),
# repository content read through the fake provider, and process caches
# emptied of what earlier examples rolled back. Every example enters it
# before it runs and leaves it afterwards.
#
# before_all builds records outside any example (spec/support/before_all.rb)
# and enters the same world around its block, so a shared record is the one a
# let would have built in the example. Built against the real content
# providers and this machine's own OS instead, a launched Job came out with
# different Steps. Register per-example setup here rather than in a bare
# config.before (spec/syrus/spec_support/spec_world_spec.rb enforces that).
module SpecWorld
  Part = Data.define(:name, :enter, :leave)

  @parts = []

  class << self
    # The block enters the part and `leave`, a proc, leaves it; both run on
    # the example (or before_all) instance and get its metadata. Defining a
    # part again replaces it.
    def part(name, leave: nil, &enter)
      @parts = @parts.reject { |part| part.name == name } + [ Part.new(name:, enter:, leave:) ]
    end

    def part_names = @parts.map(&:name)

    def enter(context, metadata)
      @parts.each { |part| context.instance_exec(metadata, &part.enter) }
    end

    def leave(context, metadata)
      @parts.reverse_each { |part| context.instance_exec(metadata, &part.leave) if part.leave }
    end
  end
end

RSpec.configure do |config|
  config.before { |example| SpecWorld.enter(self, example.metadata) }
  config.after { |example| SpecWorld.leave(self, example.metadata) }
end
