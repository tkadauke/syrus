require "rails_helper"
require "prism"

# Finished Runs, Steps and Workflows reopen only through sanctioned paths
# (formal/FINDINGS.md F197, coverage item terminal-states-absorbing). A
# column write bypasses AASM and every guard on its events, so each column
# write of `state` to anything but a literal terminal state is listed here
# with what makes it safe. Removing a reopen path means removing its entry;
# adding one means arguing, here, why it restores the Step's invariants.
RSpec.describe "Column writes that can reopen a record" do
  WRITERS = %i[update_columns update_column update_all].freeze
  TERMINAL_LITERALS = %w[
    failed cancelled succeeded skipped blocked closed resolved stale deleted completed present evicting delivering rejected
  ].freeze

  SANCTIONED = {
    # Step cancelled by the failed Workflow's cleanup, with no Run, reopened
    # when the handler's success is recovered; skips a superseded grade loop.
    "app/services/run_completion_reconciler.rb#RunCompletionReconciler#revive_terminal_cleanup_step!" =>
      "cleanup-cancelled Step, no Run, Workflow running (failed ones reopen through AASM first)",
    # Writes the recovered terminal state (always "succeeded") after the race.
    "app/services/run_completion_reconciler.rb#RunCompletionReconciler#force_state!" =>
      "terminal to succeeded only; propagation runs explicitly afterwards",
    "app/services/work_engine/repair_executor.rb#ReviveCleanupCancelledStep#perform" =>
      "cleanup-cancelled Step, no live or succeeded Run, Workflow running and idle, not superseded",
    "app/services/work_engine/repair_executor.rb#ReopenCancelledRetryUntilBarrier#perform" =>
      "cancelled barrier, no Run, dependencies settled, Workflow running, not superseded",
    "app/services/work_units/deferred_phase_resume.rb#DeferredPhaseResume#revive_cancelled_tail_after!" =>
      "tail Step cancelled by this Workflow's cleanup, no Run, Workflow queued or running, not superseded",
    "app/services/agent_questions/resume.rb#Resume#revive_cancelled_by_block!" =>
      "tail Step cancelled by the block this answer resumes, no Run, resumed Step running again",
    # Test harness only: the simulator replays a workspace recovery.
    "app/services/work_engine/simulation/runner.rb#Runner#simulate_workspace_recovery!" =>
      "simulator harness",
    # Not engine records.
    "plugins/data_invariants/app/models/data_invariants/check.rb#Check#disable_active!" =>
      "conditional updates disable queued checks and move running checks to disabling, preserving occupied slots and all terminal states",
    "plugins/achievements/app/models/achievements/reconciliation.rb#Reconciliation#claim!" =>
      "a plugin marker, not an engine record: pending to running under an atomic conditional UPDATE that never touches a completed row",
    "app/services/retry_workflow_enqueuer.rb#RetryWorkflowEnqueuer#restore_non_failed_retry_state!" =>
      "a Job, not an engine record: puts implemented back after the retry start, only from queued or running, under the Job lock",
    # RuntimeRelayCall rows are relay RPC bookkeeping, not engine records: each
    # transition is an atomic conditional UPDATE guarded by the expected state.
    "app/services/runtime_relay/hub.rb#Link#dispatch_pending" =>
      "a relay call row, not an engine record: pending to dispatched only under a conditional UPDATE on state pending",
    "app/services/runtime_relay/hub.rb#Link#expire_calls" =>
      "a relay call row, not an engine record: only pending or dispatched rows move to expired",
    "app/services/runtime_relay/worker_relay.rb#WorkerRelay#await" =>
      "a relay call row, not an engine record: only pending or dispatched rows move to expired, so an answer that raced in wins"
  }.freeze

  class ReopenWriteFinder < Prism::Visitor
    attr_reader :hits

    def initialize(path)
      @path = path
      @scopes = []
      @method = nil
      @hits = []
      super()
    end

    def visit_class_node(node) = within_scope(node.constant_path.slice.split("::").last) { super }
    def visit_module_node(node) = within_scope(node.constant_path.slice.split("::").last) { super }

    def visit_def_node(node)
      previous = @method
      @method = node.name
      super
    ensure
      @method = previous
    end

    def visit_call_node(node)
      if WRITERS.include?(node.name) && (value = state_value(node)) &&
         !(value.is_a?(Prism::StringNode) && TERMINAL_LITERALS.include?(value.unescaped))
        @hits << { key: "#{@path}##{@scopes.last}##{@method}", line: node.location.start_line }
      end
      super
    end

    private

    def within_scope(name)
      @scopes.push(name)
      yield
    ensure
      @scopes.pop
    end

    def state_value(node)
      args = node.arguments&.arguments || []
      if node.name == :update_column
        return args[1] if args.first.respond_to?(:unescaped) && args.first.unescaped == "state"

        return nil
      end

      args.each do |arg|
        next unless arg.is_a?(Prism::KeywordHashNode) || arg.is_a?(Prism::HashNode)

        arg.elements.each do |element|
          next unless element.is_a?(Prism::AssocNode) && element.key.respond_to?(:unescaped)
          return element.value if element.key.unescaped == "state"
        end
      end
      nil
    end
  end

  def writes_in(source, path)
    return [] unless WRITERS.any? { |writer| source.include?(writer.to_s) }

    finder = ReopenWriteFinder.new(path)
    Prism.parse(source).value.accept(finder)
    finder.hits
  end

  def reopen_writes
    Dir.glob("{app,lib,plugins/*/app,plugins/*/lib}/**/*.rb", base: Rails.root).sort.flat_map do |file|
      writes_in(Rails.root.join(file).read, file)
    end
  end

  it "finds the reopen writes it is meant to confine" do
    source = <<~RUBY
      class Example
        def reopen!(step)
          step.update_columns(
            state: "queued",
            finished_at: nil
          )
          step.update_columns(state: "cancelled")
        end
      end
    RUBY
    expect(writes_in(source, "example.rb")).to eq([ { key: "example.rb#Example#reopen!", line: 3 } ])
  end

  it "also detects single-column and bulk writes in separate files" do
    expect(writes_in('step.update_column(:state, "queued")', "single.rb")).to contain_exactly(include(line: 1))
    expect(writes_in('steps.update_all(state: "running")', "bulk.rb")).to contain_exactly(include(line: 1))
  end

  it "only reopens records through the sanctioned paths" do
    found = reopen_writes
    unexpected = found.reject { |hit| SANCTIONED.key?(hit[:key]) }

    expect(unexpected).to be_empty, <<~MSG
      These column writes can move a record out of a terminal state without
      its AASM guards. Use the model's events, or add the site to SANCTIONED
      with the invariant it restores:
        #{unexpected.map { |hit| "#{hit[:key]} (line #{hit[:line]})" }.join("\n  ")}
    MSG
    retired = SANCTIONED.keys - found.map { |hit| hit[:key] }
    warn "Retired reopen exceptions: #{retired.join(', ')}" if retired.any?
  end
end
