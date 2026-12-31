require "rails_helper"

# Interleaving conformance for RuntimeLivenessVerdict. The first example runs
# the real liveness reconciler beside a real RuntimeSessions::Operation, with
# only the provider calls paused. The second runs JobCleanup's real
# Timeout.timeout and finalize path. Together they exercise the two model
# transitions whose guards carry the proved properties.
RSpec.describe "RuntimeLivenessVerdict model conformance", :ci_only do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job(user:, repository:) }
  let(:run) { job.initial_run }
  let(:session) do
    RuntimeSession.create!(
      repository:, job:, workflow: run.workflow, run:, workspace_ref: "runtime",
      provider_key: "stub", display_name: "Runtime", state: "running"
    )
  end

  before { register_stub_runtime_provider! }
  after { Syrus::PluginRegistry.reset! }

  {
    live: true,
    dead: false,
    inconclusive: RuntimeError.new("probe unavailable")
  }.each do |verdict, provider_result|
    it "does not apply a #{verdict} probe after a real newer operation begins" do
      # Keep fixture creation outside the writer timeout. The probe must
      # snapshot the old operation before the new one starts.
      session
      probe_started = Queue.new
      operation_started = Queue.new
      probe_finished = Queue.new
      allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) do
        probe_started << true
        operation_started.pop
        raise provider_result if provider_result.is_a?(StandardError)

        provider_result
      end

      result = nil
      callers = [
        lambda do |_barrier|
          result = RuntimeSessions::LivenessReconciler.reconcile!(session, use_cache: false)
        ensure
          probe_finished << true
        end,
        lambda do |_barrier|
          probe_started.pop
          RuntimeSessions::Operation.new(session:, kind: :build, timeout: 1.minute).call do
            operation_started.close # Release this probe and any retry.
            probe_finished.pop
            :built
          end
        end
      ]

      run_concurrent_writers(callers, timeout: 60) do
        expect(result).to have_attributes(status: :superseded, error: nil)
        expect(session.reload).to have_attributes(state: "running", last_error: nil)
        expect(session.metadata).not_to have_key("runtime_liveness")
      end
    end
  end

  it "finalizes a real provider stop timeout as failed rather than stopping" do
    # The deadline is the behavior under test. Keep the provider blocked until
    # the real timeout interrupts it, regardless of how slowly the host runs.
    stub_const("RuntimeSessions::JobCleanup::STOP_TIMEOUT", 1.second)
    session
    blocked = Queue.new
    entered = Queue.new
    allow_any_instance_of(stub_runtime_provider_class).to receive(:stop_session) do
      entered << true
      blocked.pop
    end

    run_concurrent_writers([
      lambda do |_barrier|
        expect { RuntimeSessions::JobCleanup.new(job, trigger: "terminal").call }
          .to raise_error(RuntimeSessions::JobCleanup::Failed)
      end
    ], timeout: 60) do
      expect(entered).not_to be_empty
      expect(session.reload).to have_attributes(state: "failed", last_error: be_present)
      expect(session.current_runtime_operation).to include("state" => "completed", "outcome" => "stop_failed")
    end
  end
end
