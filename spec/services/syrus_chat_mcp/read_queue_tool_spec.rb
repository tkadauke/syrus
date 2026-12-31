require "rails_helper"

RSpec.describe Mcp::Tools::ReadQueueTool do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }
  before { clear_solid_queue_test_tables! }

  let_it_be(:user) { Factories.user(admin: true) }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "read_queue", arguments: {} } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  it "is advertised only to admins" do
    non_admin = Factories.user
    non_admin_session = ChatSession.create!(user: non_admin, repository: Factories.repository(user: non_admin))

    expect(Mcp::Sidecar.chat_tool_names(non_admin_session, tier: :deferred)).not_to include("read_queue")
    expect(Mcp::Sidecar.chat_tool_names(chat_session, tier: :deferred)).to include("read_queue")
  end

  it "rejects a non-admin direct call at runtime" do
    non_admin = Factories.user
    non_admin_session = ChatSession.create!(user: non_admin, repository: Factories.repository(user: non_admin))
    response = described_class.call(server_context: { chat_session: non_admin_session }).to_h

    expect(response[:isError]).to be(true)
    expect(response[:content].first[:text]).to eq("Unauthorized: Admin access required")
  end

  it "allows an admin direct call at runtime" do
    response = described_class.call(server_context: { chat_session: chat_session }).to_h

    expect(response[:isError]).to be_falsey
    expect(JSON.parse(response[:content].first[:text])).to include("active_workers", "pending_jobs")
  end

  it "returns a compact Solid Queue health snapshot" do
    solid_queue_process(hostname: "worker-a", pid: 101, metadata: { "queues" => "runs,chat", "thread_pool_size" => 2 })
    InstanceVersion.create!(
      hostname: "worker-a",
      role: "worker",
      version: "abc123",
      started_at: 5.minutes.ago,
      last_heartbeat_at: 10.seconds.ago,
      capabilities: { "os" => [ "linux" ] },
      capability_diagnostics: { "docker" => true }
    )
    WorkerHostHealthSample.create!(hostname: "worker-a", worker_storage_key: "storage-a", role: "worker", version: "abc123", observed_at: Time.current, cpu_used_percent: 20)
    MacosWorkerDrain.create!(worker_storage_key: "storage-a", hostname: "worker-a", state: "draining", drain_started_at: Time.current, desired_git_sha: "newsha")
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    failed_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    blocked_job = solid_queue_job(class_name: "RunJob", queue_name: "merges")
    run_job.ready_execution.update!(created_at: 2.minutes.ago)
    chat_job.ready_execution.update!(created_at: 1.minute.ago)
    failed_job.ready_execution.destroy!
    blocked_job.ready_execution.destroy!
    SolidQueue::FailedExecution.create!(job: failed_job, created_at: 1.minute.ago, error: { "message" => "boom" })
    SolidQueue::RecurringTask.create!(key: "poll", class_name: "PollAllInputSourcesJob", schedule: "*/5 * * * *", static: true, created_at: Time.current, updated_at: Time.current)
    SolidQueue::BlockedExecution.insert_all!(
      [
        {
          job_id: blocked_job.id,
          queue_name: "merges",
          concurrency_key: "job-1",
          priority: 0,
          expires_at: 5.minutes.from_now,
          created_at: Time.current
        }
      ]
    )
    SolidQueue::Pause.create!(queue_name: "control_plane", created_at: Time.current)

    response = call_tool
    payload = response_payload(response)

    expect(response[:result][:isError]).to be_falsey
    expect(payload.fetch(:active_workers)).to include(count: 1, queues: %w[chat runs])
    expect(payload.dig(:active_workers, :workers).first).to include(
      hostname: "worker-a",
      pid: 101,
      queues: %w[runs chat],
      threads: 2,
      stale: false,
      capabilities: { os: [ "linux" ] },
      capability_diagnostics: { docker: true },
      macos_worker_drain: include(state: "draining", desired_git_sha: "newsha")
    )
    expect(payload.fetch(:pending_jobs)).to include(runs: 1, chat: 1, merges: 0, videos: 0, control_plane: 0, polling: 0, indexing: 0, cleanup: 0, low_priority_maintenance: 0)
    expect(payload.fetch(:failed_jobs)).to eq(count: 1)
    expect(payload.fetch(:recurring_tasks)).to eq(count: 1)
    expect(payload.fetch(:blocked_queues)).to eq([ "merges" ])
    expect(payload.fetch(:paused_queues)).to eq([ "control_plane" ])
  end

  it "reports process capabilities from fresh worker health samples when metadata and instance records omit them" do
    solid_queue_process(hostname: "mac-mini-a", pid: 101, metadata: { "queues" => "runs-macos-arm64" })
    WorkerHostHealthSample.create!(
      hostname: "mac-mini-a",
      worker_storage_key: "storage-old",
      role: "worker",
      version: "abc123",
      observed_at: 2.minutes.ago,
      cpu_used_percent: 20,
      capabilities: { "os" => [ "linux" ] },
      capability_diagnostics: { "xcode" => false }
    )
    WorkerHostHealthSample.create!(
      hostname: "mac-mini-a",
      worker_storage_key: "storage-new",
      role: "worker",
      version: "abc123",
      observed_at: 1.minute.ago,
      cpu_used_percent: 20,
      capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] },
      capability_diagnostics: { "xcode" => true }
    )
    MacosWorkerDrain.create!(
      worker_storage_key: "storage-new",
      hostname: "mac-mini-a",
      state: "draining",
      drain_started_at: Time.current,
      desired_git_sha: "newsha"
    )

    payload = response_payload(call_tool)

    expect(payload.dig(:active_workers, :workers).first).to include(
      hostname: "mac-mini-a",
      capabilities: { os: [ "macos" ], arch: [ "arm64" ] },
      capability_diagnostics: { xcode: true },
      macos_worker_drain: include(state: "draining")
    )
  end

  def solid_queue_job(class_name:, queue_name:)
    SolidQueue::Job.create!(
      class_name: class_name,
      queue_name: queue_name,
      priority: 0,
      arguments: { "arguments" => [] },
      created_at: Time.current,
      updated_at: Time.current
    )
  end

  def solid_queue_process(kind: "Worker", hostname:, pid:, metadata: {})
    SolidQueue::Process.create!(
      kind: kind,
      name: "#{kind.downcase}-#{pid}",
      hostname: hostname,
      pid: pid,
      last_heartbeat_at: Time.current,
      created_at: Time.current,
      metadata: metadata
    )
  end
end
