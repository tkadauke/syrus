require "rails_helper"

# End-to-end acceptance for a Runtime startup that outlives the MCP caller
# budget. Every step goes through the public runtime_* tools a coworker uses,
# against the deterministic ScriptedRuntimeProvider fixture. The suite is
# written against the split brain seen on a production Session: durable state
# `timed_out / abandoned_after_restart`, fence released as heartbeat-expired,
# and then the provider produced a usable sign-in DOM before disappearing.
RSpec.describe "Runtime slow-startup acceptance", full_chat_access: :all do
  include_context "with scripted runtime provider"

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:other_repository) { Factories.repository(user: user, owner: "acme", name: "other") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:job) { Factories.job_record(repository: repository, user: user, state: "running") }
  let(:checkout) { Dir.mktmpdir("job-runtime-checkout") }
  let(:caller_budget) { 0.01.seconds }
  let(:started_at) { Time.zone.parse("2026-03-01 12:00:00") }
  let(:tools) do
    [ Mcp::Tools::RuntimeStartTool, Mcp::Tools::RuntimeStatusTool, Mcp::Tools::RuntimeLogsTool,
      Mcp::Tools::RuntimeSnapshotTool, Mcp::Tools::RuntimeStopTool ]
  end

  before do
    chat_session.chat_attachments.create!(attachable: other_repository)
    stub_const("RuntimeSessions::Operation::DEFAULT_TIMEOUT", caller_budget)
    allow(ChatWorkspace).to receive(:materialize_repository!)
    allow(ChatWorkspace).to receive(:repo_path_for).and_return(Pathname.new(checkout))
    allow(ChatWorkspace).to receive(:runtime_workspace_path_for).and_return(Pathname.new(checkout))
    allow(ChatWorkspace).to receive(:refresh_runtime_source!).and_return(
      workspace_path: checkout, source_revision: "rev-source", source_target_ref: "main", source_target_revision: "rev-target"
    )
    # The Job owns the Runtime, exactly like a coworker workflow Run.
    tools.each { |tool| allow(tool).to receive(:runtime_context_from).and_return([ chat_session, job, nil ]) }
    travel_to(started_at)
  end

  after { FileUtils.rm_rf(checkout) }

  def call(tool, **arguments) = tool.call(server_context: { chat_session: chat_session }, **arguments)
  def body(response) = JSON.parse(response.content.first[:text], symbolize_names: true)
  def start(**arguments) = call(Mcp::Tools::RuntimeStartTool, provider: "scripted", repository_slug: repository.slug, **arguments)
  def status(session) = body(call(Mcp::Tools::RuntimeStatusTool, session_id: session.id))
  def snapshot(session) = call(Mcp::Tools::RuntimeSnapshotTool, session_id: session.id)
  def messages(session) = session.reload.runtime_operation_logs.map { |entry| entry.fetch("message") }
  def operation(session) = session.reload.current_runtime_operation
  def settle_late_finisher(session, outcome)
    Timeout.timeout(60) { sleep 0.01 until operation(session)&.fetch("outcome", nil) == outcome || session.reload.state == "stopped" }
  end

  # Starts a startup that outlives the caller budget and returns its session.
  def start_slow
    first = start
    expect(first).not_to be_error
    expect(body(first)).to include(state: "starting", next_action: include(tool: "runtime_status"))
    RuntimeSession.find(body(first).fetch(:id))
  end

  def expect_no_usable_output(session)
    # Either the tool refuses (terminal/fenced session) or the provider has
    # nothing to show; a sign-in DOM is only ever valid for a live session.
    response = snapshot(session)
    expect(response.content.first[:text]).not_to include(ScriptedRuntimeProvider::SIGN_IN_DOM)
    expect(response).to be_error unless session.reload.state == "starting"
  end

  def expect_clean(session)
    expect(script.live_resources).to be_empty
    expect(script.live_ports).to be_empty
    expect(script.markers_present).to be_empty
    expect(session.runtime_control_leases.where(state: "active")).to be_empty
  end

  it "keeps a slow startup fenced, pollable and single-session until the provider succeeds" do
    session = start_slow
    first_operation = operation(session)

    expect(session).to have_attributes(repository: repository, job: job, workspace_ref: checkout, state: "starting")
    expect(RuntimeSession.where(repository: other_repository)).to be_empty
    expect(first_operation).to include("kind" => "startup", "state" => "active", "outcome" => "provider_still_running")

    # Polling and concurrent reuse while the provider is still working, past
    # the caller budget but inside the durable deadline.
    [ 45.seconds, 2.minutes, 4.minutes + 59.seconds ].each do |elapsed|
      travel_to(started_at + elapsed)
      polled = status(session)
      expect(polled).to include(id: session.id, state: "starting", operation: include(id: first_operation["id"], state: "active"))
      reuse = body(start)
      expect(reuse).to include(id: session.id, state: "starting", next_action: include(tool: "runtime_status"))
      expect(reuse[:operation]).to include(id: first_operation["id"])
      expect_no_usable_output(session)
    end
    expect(RuntimeSession.count).to eq(1)
    expect(script.calls[:start_session]).to eq(1)

    script.release!(:succeed)
    settle_late_finisher(session, "late_succeeded")

    polled = status(session)
    expect(polled).to include(
      id: session.id, state: "running", last_error: nil,
      metadata: include(source_revision: "rev-source", source_target_ref: "main", source_target_revision: "rev-target"),
      operation: include(id: first_operation["id"], state: "completed", outcome: "late_succeeded")
    )
    expect(polled[:ownership]).to include(type: "job", job_id: job.id)
    expect(body(call(Mcp::Tools::RuntimeSnapshotTool, session_id: session.id))).to eq(dom: ScriptedRuntimeProvider::SIGN_IN_DOM)

    2.times { RuntimeSessions::JobCleanup.new(job, trigger: "closed:cancelled").call }
    expect(session.reload.state).to eq("stopped")
    expect_clean(session)
    expect(RuntimeSession.count).to eq(1)
  end

  it "reports a provider failure that arrives after the caller timeout with its cause" do
    session = start_slow
    travel_to(started_at + 1.minute)
    script.release!(:fail)
    settle_late_finisher(session, "late_failed")

    polled = status(session)
    expect(polled).to include(
      state: "failed", last_error: a_string_including("browser process exited during startup"),
      operation: include(outcome: "late_failed", state: "completed")
    )
    expect(messages(session)).to include(a_string_including("late failed", "browser process exited during startup"))
    expect_no_usable_output(session)
    expect_clean(session)
  end

  describe "durable deadline" do
    let(:deadline) { started_at + RuntimeSessions::Operation::DEFAULT_PROVIDER_DEADLINE }

    it "never abandons the operation before the deadline, even if the provider looks gone" do
      session = start_slow
      allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(:dead)

      travel_to(deadline - 1.second)
      expect(status(session)).to include(state: "starting", operation: include(state: "active"))
      expect(RuntimeSessions::Operation.reconcile_expired!(RuntimeSession.find(session.id))).to include("state" => "active")
      script.release!(:succeed)
      settle_late_finisher(session, "late_succeeded")
      expect(session.reload.state).to eq("running")
    end

    it "abandons exactly at the deadline when the provider resource is conclusively gone" do
      session = start_slow
      allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(:dead)

      travel_to(deadline)
      polled = status(session)

      expect(polled).to include(
        state: "failed", last_error: a_string_including("lost its provider resource"),
        operation: include(state: "timed_out", outcome: "provider_gone")
      )
      expect(messages(session)).to include(a_string_including("lost its provider resource"))

      # The deterministic provider call is still blocked even though durable
      # reconciliation proved its resource gone. Release it and verify that
      # the late result is quarantined instead of leaking into another example.
      script.release!(:succeed)
      Timeout.timeout(60) { sleep 0.01 until messages(session).any? { |message| message.include?("quarantined") } }
      expect(session.reload.state).to eq("failed")
      expect_clean(session)
    end

    it "keeps a still-live provider fenced through the grace period, then times out durably" do
      session = start_slow
      allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(:live)
      grace = RuntimeSessions::Operation::EXPIRY_GRACE

      travel_to(deadline)
      expect(status(session)).to include(state: "starting", operation: include(state: "active"))
      travel_to(deadline + grace - 1.second)
      expect(status(session)).to include(state: "starting", operation: include(state: "active"))

      travel_to(deadline + grace)
      expect(status(session)).to include(
        state: "failed", operation: include(state: "timed_out", outcome: "provider_deadline_exceeded"),
        last_error: a_string_including("exceeded its durable deadline")
      )

      script.release!(:succeed)
      Timeout.timeout(60) { sleep 0.01 until messages(session).any? { |message| message.include?("quarantined") } }
      expect(session.reload).to have_attributes(state: "failed")
      expect_no_usable_output(session)
      expect_clean(session)
    end
  end

  it "quarantines a late success after restart reconciliation released the fence" do
    session = start_slow
    travel_to(started_at + RuntimeSessions::Operation::DEFAULT_PROVIDER_DEADLINE)

    # A restarted worker reconciles from a fresh record; the provider has not
    # produced a resource yet, so the operation is conclusively gone.
    reconciled = RuntimeSessions::Operation.reconcile_expired!(RuntimeSession.find(session.id))
    expect(reconciled).to include("state" => "timed_out", "outcome" => "provider_gone")
    terminal_state = status(session)
    expect(terminal_state).to include(state: "failed")

    # The late provider callback must neither revive the session nor leave a
    # live process behind.
    script.release!(:succeed)
    Timeout.timeout(60) { sleep 0.01 until messages(session).any? { |message| message.include?("quarantined") } }

    expect(status(session)).to include(state: "failed", operation: include(state: "timed_out", outcome: "provider_gone"))
    expect(status(session)[:last_error]).to eq(terminal_state[:last_error])
    expect_no_usable_output(session)
    expect(script.calls[:snapshot]).to eq(0)
    expect_clean(session)
    expect(messages(session)).to include(a_string_including("result quarantined"))
  end

  it "releases a lifecycle lease only after a fenced retry reaches a terminal outcome" do
    first = start_slow
    script.release!(:fail)
    settle_late_finisher(first, "late_failed")
    lease = RuntimeControlLease.acquire!(
      runtime_session: first, owner: "agent", owner_ref: "job:#{job.id}", mode: "lifecycle", reason: "retry"
    )

    retried = body(start)
    expect(retried).to include(id: first.id, state: "starting")
    expect(lease.reload.state).to eq("active")

    travel_to(started_at + RuntimeSessions::Operation::DEFAULT_PROVIDER_DEADLINE + RuntimeSessions::Operation::EXPIRY_GRACE)
    allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(:inconclusive)
    expect(status(first)).to include(state: "failed", operation: include(outcome: "provider_deadline_exceeded"))
    expect(lease.reload.state).not_to eq("active")

    script.release!(:succeed)
    Timeout.timeout(60) { sleep 0.01 until messages(first).any? { |message| message.include?("quarantined") } }
    expect(first.reload.state).to eq("failed")
    expect_no_usable_output(first)
    expect_clean(first)
  end

  it "keeps the operation pollable when the caller is cancelled mid-startup" do
    stub_const("RuntimeSessions::Operation::DEFAULT_TIMEOUT", 30.seconds)
    caller = Thread.new do
      Thread.current.report_on_exception = false
      start
    end
    script.wait_for_start!
    session = nil
    Timeout.timeout(60) { sleep 0.01 until (session = RuntimeSession.last) }
    caller.raise(Interrupt, "caller cancelled")
    expect { caller.join }.to raise_error(Interrupt)

    expect(status(session)).to include(state: "starting", operation: include(state: "active"))
    script.release!(:succeed)
    settle_late_finisher(session, "late_succeeded")
    expect(status(session)).to include(state: "running", operation: include(outcome: "late_succeeded"))
  end

  describe "Job cleanup while startup is in flight" do
    it "stops the late resource, leaves nothing behind and tolerates repeated cleanup" do
      session = start_slow
      script.fail_next_stops!(1)

      expect { RuntimeSessions::JobCleanup.new(job, trigger: "closed:cancelled").call }
        .to raise_error(RuntimeSessions::JobCleanup::Failed)
      expect(session.reload.state).to eq("failed")

      script.release!(:succeed)
      # The late callback belongs to a superseded operation: it is cleaned up
      # (not adopted) and the session stays terminal.
      Timeout.timeout(60) { sleep 0.01 until messages(session).any? { |message| message.include?("after supersession") } }
      expect(script.calls[:stop_session]).to eq(2)
      expect(script.live_resources).to be_empty
      2.times { RuntimeSessions::JobCleanup.new(job, trigger: "closed:cancelled").call }

      expect(session.reload.state).to eq("stopped")
      expect_no_usable_output(session)
      expect_clean(session)
    end
  end

  it "reports provider disappearance after a successful start as a truthful failure" do
    session = start_slow
    script.release!(:succeed)
    settle_late_finisher(session, "late_succeeded")
    script.disappear!(session.id)

    polled = status(session)

    expect(polled).to include(state: "failed")
    expect(polled[:last_error]).to be_present
    expect_no_usable_output(session)
  end

  describe "empty and malformed provider responses" do
    %i[empty malformed].each do |outcome|
      it "never leaves a #{outcome} response exposed as a usable session" do
        session = start_slow
        script.release!(outcome)
        settle_late_finisher(session, "late_succeeded") if outcome == :empty
        Timeout.timeout(60) { sleep 0.01 until operation(session)&.fetch("state", nil) == "completed" }

        polled = status(session)

        expect(polled[:state]).to eq("failed") unless polled[:state] == "running"
        expect_no_usable_output(session)
        expect(script.live_resources).to be_empty
      end
    end
  end
end

# The browser panel and the MCP tools must describe the same lifecycle.
RSpec.describe "Runtime slow-startup browser/status agreement", type: :request do
  include_context "with scripted runtime provider"

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }

  it "shows the same state, operation and cause as runtime_status through a slow start and its late failure" do
    sign_in_as(user)
    session = RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "scripted",
      display_name: "Scripted Provider", state: "starting",
      metadata: { "runtime_operation" => {
        "id" => "op-1", "kind" => "startup", "state" => "active", "outcome" => "provider_still_running",
        "deadline_at" => 3.minutes.from_now.iso8601, "heartbeat_at" => Time.current.iso8601
      } }
    )

    panel = lambda do
      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions"
      JSON.parse(response.body).fetch("runtime_sessions").find { |entry| entry["id"] == session.id }
    end
    tool = lambda do
      response = Mcp::Tools::RuntimeStatusTool.call(server_context: { chat_session: chat_session }, session_id: session.id)
      JSON.parse(response.content.first[:text])
    end

    [ panel.call, tool.call ].tap do |both|
      expect(both.map { |entry| entry["state"] }).to eq(%w[starting starting])
      expect(both.map { |entry| entry.dig("operation", "id") }).to eq(%w[op-1 op-1])
    end

    session.update!(
      state: "failed", last_error: "RuntimeSessionProviders::ConfigurationError: browser process exited during startup",
      metadata: session.metadata.merge("runtime_operation" => session.metadata["runtime_operation"].merge(
        "state" => "completed", "outcome" => "late_failed"
      ))
    )

    both = [ panel.call, tool.call ]
    expect(both.map { |entry| entry["state"] }).to eq(%w[failed failed])
    expect(both.map { |entry| entry["last_error"] }.uniq.size).to eq(1)
    expect(both.map { |entry| entry.dig("operation", "outcome") }).to eq(%w[late_failed late_failed])
  end
end
