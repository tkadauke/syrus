module InlineRunHandlers
  # Exercise the worker's real claim, successor selection and queue hand-back.
  # Supply the successor at the normal Step completion boundary.
  def drive_inline(run, successor_kind:, &during_step)
    executed = []
    handler = Class.new(Steps::Base) do
      define_method(:call) do
        executed << self.run.id
        return if self.run.id == run.id
        raise Steps::Base::RunEndedExternally
      end
    end
    allow(Steps::LifecyclePropagation).to receive(:succeeded!).and_call_original
    allow(Steps::LifecyclePropagation).to receive(:succeeded!).with(run.step) { during_step.call }
    allow(Steps).to receive(:handler_for).and_call_original
    [ run.step.kind, successor_kind ].uniq.each do |kind|
      allow(Steps).to receive(:handler_for).with(kind).and_return(handler)
    end

    RunJob.perform_now(run.id)
    executed
  end
end
