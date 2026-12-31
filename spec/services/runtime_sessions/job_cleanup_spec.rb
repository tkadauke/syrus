require "rails_helper"

RSpec.describe RuntimeSessions::JobCleanup do
  include ActiveJob::TestHelper
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:chat) { ChatSession.create!(user:, repository:, title: "Runtime acceptance") }
  let_it_be(:job) { Factories.job(user:, repository:) }
  let_it_be(:other_job) { Factories.job(user:, repository:) }
  let(:run) { job.initial_run }
  let(:other_run) { other_job.initial_run }
  let(:provider) { stub_runtime_provider_class.new }

  before do
    register_stub_runtime_provider!
    allow(stub_runtime_provider_class).to receive(:new).and_return(provider)
    allow(provider).to receive(:stop_session).and_call_original
  end

  after { Syrus::PluginRegistry.reset! }

  def runtime_for(owner_job, owner_run, state: "running", chat_session: chat)
    RuntimeSession.create!(
      repository:, chat_session:, job: owner_job, workflow: owner_run.workflow, run: owner_run,
      workspace_ref: "/runtime/jobs/#{owner_job.id}", provider_key: "stub",
      display_name: "Job runtime", state:
    )
  end

  it "stops every session durably owned by the Job without touching chat or other-Job sessions" do
    first = runtime_for(job, run)
    first_lease = RuntimeControlLease.acquire!(runtime_session: first, owner: "agent", mode: "input")
    retried = RuntimeSession.create!(
      repository:, chat_session: chat, job:, workflow: run.workflow, run:,
      workspace_ref: "/runtime/jobs/#{job.id}/retry", provider_key: "stub",
      display_name: "Retried runtime", state: "failed"
    )
    other = runtime_for(other_job, other_run)
    interactive = RuntimeSession.create!(
      repository:, chat_session: chat, workspace_ref: "/runtime/interactive", provider_key: "stub",
      display_name: "Interactive", state: "running"
    )

    described_class.new(job, trigger: "closed:cancelled").call

    expect(provider).to have_received(:stop_session).with(first.id).once
    expect(provider).to have_received(:stop_session).with(retried.id).once
    expect(provider).not_to have_received(:stop_session).with(other.id)
    expect(provider).not_to have_received(:stop_session).with(interactive.id)
    expect([ first.reload.state, retried.reload.state ]).to eq(%w[stopped stopped])
    expect(first_lease.reload).to have_attributes(state: "cancelled", cancel_reason: "runtime session stopped")
    expect([ other.reload.state, interactive.reload.state ]).to eq(%w[running running])
    expect(first.metadata.fetch("job_cleanup_attempts").last).to include(
      "job_id" => job.id, "workflow_id" => run.workflow.id, "run_id" => run.id,
      "trigger" => "closed:cancelled", "provider_resource_disposition" => "stopped"
    )
  end

  # Regression: the cleanup's operation had no deadline_at, and Operation reads
  # a blank deadline as elapsed, so a startup racing the stop could begin over
  # it (or time it out) while the provider was still being stopped.
  it "keeps its operation active and unexpired while the provider stop runs" do
    session = runtime_for(job, run)
    seen = nil
    allow(provider).to receive(:stop_session).with(session.id) do
      seen = RuntimeSessions::Operation.reconcile_expired!(session.reload)
      expect(session.reload.state).to eq("stopping")
      true
    end

    described_class.new(job, trigger: "closed:cancelled").call

    expect(seen).to include("kind" => "job_cleanup", "state" => "active")
    expect(Time.iso8601(seen.fetch("deadline_at"))).to be > Time.current
    expect(session.reload.state).to eq("stopped")
  end

  it "is idempotent and retains a durable retryable failure audit" do
    session = runtime_for(job, run)
    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")
    allow(provider).to receive(:stop_session).with(session.id).and_raise("provider unavailable")

    expect { described_class.new(job, trigger: "closed:failed").call }
      .to raise_error(described_class::Failed)
    expect(session.reload).to have_attributes(state: "failed", last_error: /provider unavailable/)
    expect(lease.reload.state).to eq("active")
    expect(session.metadata.fetch("job_cleanup_attempts").last).to include(
      "state" => "failed", "provider_resource_disposition" => "stop_failed"
    )

    allow(provider).to receive(:stop_session).with(session.id).and_return(true)
    expect { described_class.new(job, trigger: "closed:failed").call }.not_to raise_error
    expect(session.reload.state).to eq("stopped")
    expect(lease.reload.state).to eq("cancelled")

    described_class.new(job, trigger: "closed:failed").call
    expect(provider).to have_received(:stop_session).with(session.id).twice
    expect(session.reload.metadata.fetch("job_cleanup_attempts").last).to include(
      "provider_resource_disposition" => "already_stopped"
    )
  end

  it "redacts and bounds provider failures before persisting or raising them" do
    session = runtime_for(job, run)
    secret = "ghp_abcdefghijklmnopqrstuvwxyz1234567890"
    provider_error = "stop failed at https://x-access-token:#{secret}@github.com/acme/runtime #{"x" * 2_000}"
    allow(provider).to receive(:stop_session).with(session.id).and_raise(provider_error)

    raised_message = nil
    expect { described_class.new(job, trigger: "closed:failed").call }
      .to raise_error(described_class::Failed) { |error| raised_message = error.message }

    session.reload
    attempt_error = session.metadata.fetch("job_cleanup_attempts").last.fetch("error")
    operation_error = session.metadata.fetch("runtime_operation").fetch("error")
    exposed_errors = [ raised_message, session.last_error, attempt_error, operation_error ]
    expect(exposed_errors).to all(include(CommandRedactor::REDACTED))
    expect(exposed_errors).to all(satisfy { |message| message.exclude?(secret) })
    expect(exposed_errors).to all(
      satisfy { |message| message.bytesize <= described_class::ERROR_MAX_BYTES }
    )
  end

  it "bounds the aggregate exception while retaining each session's failure audit" do
    sessions = 3.times.map do |index|
      RuntimeSession.create!(
        repository:, chat_session: chat, job:, workflow: run.workflow, run:,
        workspace_ref: "/runtime/jobs/#{job.id}/aggregate-#{index}", provider_key: "stub",
        display_name: "Job runtime #{index}", state: "running"
      )
    end
    allow(provider).to receive(:stop_session).and_raise("provider failure #{"x" * 2_000}")

    aggregate_error = nil
    expect { described_class.new(job, trigger: "closed:failed").call }
      .to raise_error(described_class::Failed) { |error| aggregate_error = error.message }

    expect(aggregate_error.bytesize).to eq(described_class::ERROR_MAX_BYTES)
    expect(provider).to have_received(:stop_session).exactly(sessions.size).times
    sessions.each do |session|
      attempt = session.reload.metadata.fetch("job_cleanup_attempts").last
      expect(session).to have_attributes(state: "failed", last_error: a_string_including("provider failure"))
      expect(attempt).to include(
        "state" => "failed", "provider_resource_disposition" => "stop_failed"
      )
    end
  end

  it "enqueues cleanup when a Job enters any terminal state" do
    expect { job.update!(state: "no_change_needed") }
      .to have_enqueued_job(RuntimeSessionJobCleanupJob)
      .with(job.id, trigger: "no_change_needed")
      .on_queue("cleanup")
  end
end
