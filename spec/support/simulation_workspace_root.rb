# Work-engine simulations create real workspace directories and refuse to claim
# one that already exists (WorkEngine::Simulation::Runner never deletes a
# workspace it did not make). Database rows roll back between examples but
# directories under the spec data root do not, and Workflow ids are reused, so
# a directory left by any earlier example made a simulation example fail
# depending on test order. Start each simulation from an empty workspace root;
# the root is this spec process's own (spec/support/data_root.rb).
RSpec.configure do |config|
  config.before(:each, :work_engine_simulation_assertions) do
    FileUtils.rm_rf(WorkflowWorkspace.data_root.join("workflows"))
  end
end
