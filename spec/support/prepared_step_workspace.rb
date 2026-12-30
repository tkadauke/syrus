# Keep workspace behavior available to the step while replacing the clone
# and, where needed, pointing it at a checkout owned by the example.
module PreparedStepWorkspace
  def prepared_step_workspace(workflow, **attributes)
    WorkflowWorkspace.new(workflow).tap do |workspace|
      allow(workspace).to receive_messages(setup: nil, **attributes)
    end
  end
end

RSpec.configure do |config|
  config.include PreparedStepWorkspace, file_path: %r{/spec/services/steps/}
end
