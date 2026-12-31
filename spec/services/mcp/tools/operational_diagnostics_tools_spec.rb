require "rails_helper"

RSpec.describe Mcp::Tools::OperationalDiagnosticsTools do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: admin) }
  let_it_be(:admin_chat) { ChatSession.create!(user: admin, repository: repository, title: "Operations") }
  let_it_be(:member_chat) { ChatSession.create!(user: member, title: "Operations") }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: admin, name: "Maya", handle: "maya", workspace_repo: repository.remote_url)
  end
  let_it_be(:coworker_chat) { ChatSession.create!(user: admin, repository: repository, title: "Maya") }
  let(:scope) { Syrus::EffectScope.new(label: "operational diagnostics tools spec") }

  let(:tool_names) do
    %w[
      read_metrics_diagnostics read_worker_occupancy read_workflow_timeline
      read_workflow_waterfall read_admission_diagnostics diagnose_run_queue
    ]
  end

  before do
    Coworkers::Chat.create!(coworker: coworker, chat_session: coworker_chat, role: "main")
    Coworkers::ChatExtension.install_into(scope)
  end

  after { scope.dispose }

  def names_for(chat)
    Mcp::Sidecar.chat_tools(chat.reload, tier: :essential).map { |tool| McpToolRegistry.tool_name_for(tool) }
  end

  def parsed(response)
    JSON.parse(response.content.first.fetch(:text))
  end

  def allow_coworker_diagnostics!
    McpToolRegistry.entries(surface: :coworker).select { |entry| tool_names.include?(entry.tool_name) }.each do |entry|
      PermissionRule.create!(
        owner_user: admin, created_by_user: admin, updated_by_user: admin,
        subject_selector_type: "agent", subject_selector_id: coworker.id.to_s,
        subject_role_keys: [], capability: entry.descriptor.capability, operation: entry.descriptor.operation,
        resource_type: entry.descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {},
        policy: "allow", policy_layer: "agent", source: "operator", provenance: {}
      )
    end
  end

  it "uses the same canonical implementations and schemas on regular and coworker surfaces" do
    chat_entries = McpToolRegistry.entries(surface: :chat).select { |entry| tool_names.include?(entry.tool_name) }
    coworker_entries = McpToolRegistry.entries(surface: :coworker).select { |entry| tool_names.include?(entry.tool_name) }

    expect(chat_entries.map(&:tool_name)).to contain_exactly(*tool_names)
    expect(coworker_entries.map(&:tool_name)).to contain_exactly(*tool_names)
    expect(coworker_entries.index_by(&:tool_name).transform_values(&:tool))
      .to eq(chat_entries.index_by(&:tool_name).transform_values(&:tool))
    expect(coworker_entries).to all(have_attributes(capability: :"ops.read_logs", mutation: false))
  end

  it "advertises requestable diagnostics to coworkers but not ordinary unauthorized chats" do
    expect(names_for(admin_chat)).to include(*tool_names)
    expect(names_for(member_chat)).not_to include(*tool_names)
    expect(names_for(coworker_chat)).to include(*tool_names)

    coworker.grants.create!(capability: "ops.read_logs", approval_policy: "auto")
    expect(names_for(coworker_chat)).to include(*tool_names)
  end

  it "returns the same capped, redacted, action-free admission shape across authorized surfaces" do
    coworker.grants.create!(capability: "ops.read_logs", approval_policy: "auto")
    allow_coworker_diagnostics!
    allow(Time).to receive(:current).and_return(Time.current)
    payload = {
      generated_at: Time.current.iso8601, active_consumers: [], recent_top_consumers: [], delayed_work: [],
      low_confidence_profiles: [], admission_overrides: [], secret: "token=hidden", actions: [ "retry" ]
    }
    diagnostics = Admin::ResourceAdmissionDiagnosticsPayload.new
    allow(diagnostics).to receive(:as_json).and_return(payload)
    allow(Admin::ResourceAdmissionDiagnosticsPayload).to receive(:new).and_return(diagnostics)

    tool = described_class::ReadAdmissionDiagnosticsTool
    regular = parsed(tool.call(server_context: { chat_session: admin_chat }))
    coworker_result = parsed(tool.call(server_context: { chat_session: coworker_chat }))

    expect(coworker_result).to eq(regular)
    expect(regular).to include("source" => "Admin::ResourceAdmissionDiagnosticsPayload", "read_only" => true)
    expect(regular.to_json).not_to include("hidden")
    expect(regular.dig("data", "actions")).to be_nil
  end

  it "rejects direct invocation without regular admin or coworker grant authority" do
    tool = described_class::ReadAdmissionDiagnosticsTool
    expect(Admin::ResourceAdmissionDiagnosticsPayload).not_to receive(:new)

    expect(tool.call(server_context: { chat_session: member_chat })).to be_error
    coworker_response = tool.call(server_context: { chat_session: coworker_chat })
    expect(parsed(coworker_response)).to include(
      "approval_policy" => "queue",
      "message" => I18n.t("server.permissions.coworker_request_waiting")
    )
  end

  it "does not expose a Run outside the granted coworker's repository visibility" do
    hidden_repository = Factories.repository
    hidden_job = Factories.job_with_run(repository: hidden_repository)
    hidden_run = Factories.run(job: hidden_job)
    coworker.grants.create!(capability: "ops.read_logs", approval_policy: "auto")
    allow_coworker_diagnostics!

    response = described_class::DiagnoseRunQueueTool.call(
      server_context: { chat_session: coworker_chat }, run_id: hidden_run.id
    )

    expect(response).to be_error
    expect(response.content.first.fetch(:text)).to include("not found or not visible")
  end

  it "delegates historical metrics to the existing dashboard payload" do
    allow(MetricsDashboard).to receive(:enabled?).and_return(true)
    allow(MetricsDashboard::DashboardPayload).to receive(:build) { |window:, **| { window:, panels: [] } }

    response = described_class::ReadMetricsDiagnosticsTool.call(
      server_context: { chat_session: admin_chat }, window: "24h"
    )

    expect(parsed(response)).to include("source" => "MetricsDashboard::DashboardPayload")
    expect(parsed(response).dig("data", "window")).to eq("24h")
  end

  it "passes time and host filters to the existing live occupancy query and caps workers" do
    allow(WorkerTimeline).to receive(:enabled?).and_return(true)
    allow(WorkerTimeline::LiveWorkersQuery).to receive(:call).and_return(workers: Array.new(60) { |id| { id: id } })

    response = described_class::ReadWorkerOccupancyTool.call(
      server_context: { chat_session: admin_chat }, from: "2026-10-31T10:00:00Z",
      to: "2026-10-31T11:00:00Z", hostname: "worker-a", status: [ "busy" ]
    )

    expect(WorkerTimeline::LiveWorkersQuery).to have_received(:call).with(hash_including(
      from: Time.zone.parse("2026-10-31T10:00:00Z"), to: Time.zone.parse("2026-10-31T11:00:00Z"),
      hostname: "worker-a", status: [ "busy" ]
    ))
    expect(parsed(response).dig("data", "workers").size).to eq(50)
  end

  it "removes occupancy details and derived counts outside a granted coworker's attached repositories" do
    visible_job = Factories.job_with_run(repository: repository)
    hidden_job = Factories.job_with_run(repository: Factories.repository)
    coworker.grants.create!(capability: "ops.read_logs", approval_policy: "auto")
    allow_coworker_diagnostics!
    allow(WorkerTimeline).to receive(:enabled?).and_return(true)
    allow(WorkerTimeline::LiveWorkersQuery).to receive(:call).and_return(
      summary: { busy: 1, used_slots: 2, total_slots: 2 },
      diagnostics: { stale_terminal_descendants: [
        { job_id: visible_job.id, job_title: "Visible stale" },
        *Array.new(100) { |index| { job_id: visible_job.id, run_id: index } },
        { job_id: hidden_job.id, job_title: "Hidden stale", command: "hidden stale command" }
      ] },
      workers: [ {
        status: "busy", capacity_exceeded: false,
        occupancy: { used: 2, total: 2, slots: 2 },
        pools: [ { capacity: 2, used: 2, status: "busy", slots: [
          { id: "visible", attribution: "run", run_id: 1, job_id: visible_job.id, job_title: "Visible" },
          { id: "hidden", attribution: "run", run_id: 2, job_id: hidden_job.id, job_title: "Hidden", command: "secret command" }
        ] } ]
      } ]
    )

    response = described_class::ReadWorkerOccupancyTool.call(server_context: { chat_session: coworker_chat })

    data = parsed(response).fetch("data")
    slots = data.dig("workers", 0, "pools", 0, "slots")
    expect(slots).to contain_exactly(include("job_id" => visible_job.id, "job_title" => "Visible"))
    stale_descendants = data.dig("diagnostics", "stale_terminal_descendants")
    expect(stale_descendants.size).to eq(100)
    expect(stale_descendants).to include(include("job_id" => visible_job.id, "job_title" => "Visible stale"))
    expect(data.dig("workers", 0, "occupancy")).to eq("used" => 1, "total" => 2, "slots" => 1)
    expect(data.fetch("summary")).to include("used_slots" => 1, "total_slots" => 2, "busy" => 1)
    expect(response.content.first.fetch(:text)).not_to include("Hidden", "hidden stale", "secret command")
  end

  it "rejects inverted and oversized timeline ranges before querying" do
    allow(WorkerTimeline).to receive(:enabled?).and_return(true)
    allow(WorkerTimeline::LiveWorkersQuery).to receive(:call)

    inverted = described_class::ReadWorkerOccupancyTool.call(
      server_context: { chat_session: admin_chat }, from: "2026-10-31T11:00:00Z", to: "2026-10-31T10:00:00Z"
    )
    oversized = described_class::ReadWorkflowTimelineTool.call(
      server_context: { chat_session: admin_chat }, from: "2026-10-01T10:00:00Z", to: "2026-10-31T10:00:00Z"
    )

    expect(inverted.content.first.fetch(:text)).to include("from must be before to")
    expect(oversized.content.first.fetch(:text)).to include("time range cannot exceed 7 days")
    expect(WorkerTimeline::LiveWorkersQuery).not_to have_received(:call)
  end

  it "applies the same strict ordering rule as worker health" do
    allow(WorkerTimeline).to receive(:enabled?).and_return(true)
    allow(WorkerTimeline::LiveWorkersQuery).to receive(:call)

    response = described_class::ReadWorkerOccupancyTool.call(
      server_context: { chat_session: admin_chat },
      from: "2026-12-10T17:02:00Z", to: "2026-12-10T17:02:00Z"
    )

    expect(response.content.first.fetch(:text)).to include("from must be before to")
    expect(WorkerTimeline::LiveWorkersQuery).not_to have_received(:call)
  end

  it "passes repository and Job filters plus the caller's visibility scope to the macro query" do
    allow(WorkerTimeline).to receive(:enabled?).and_return(true)
    allow(Timeline::MacroQuery).to receive(:call).and_return(lanes: [], pending: [])

    described_class::ReadWorkflowTimelineTool.call(
      server_context: { chat_session: admin_chat }, repository_id: repository.id, job_id: 123, hostname: "worker-a"
    )

    expect(Timeline::MacroQuery).to have_received(:call) do |arguments|
      expect(arguments).to include(repository_id: repository.id, job_id: 123, hostname: "worker-a")
      expect(arguments.fetch(:allowed_job_ids)).to be_an(ActiveRecord::Relation)
    end
  end

  it "limits coworker timelines, waterfalls, Runs, and admission rows to attached repositories" do
    visible_job = Factories.job_with_run(repository: repository)
    hidden_job = Factories.job_with_run(repository: Factories.repository)
    hidden_workflow = hidden_job.workflows.first
    hidden_run = Factories.run(job: hidden_job)
    coworker.grants.create!(capability: "ops.read_logs", approval_policy: "auto")
    allow_coworker_diagnostics!
    allow(WorkerTimeline).to receive(:enabled?).and_return(true)
    allow(Timeline::MacroQuery).to receive(:call).and_return(lanes: [], pending: [])
    diagnostics = Admin::ResourceAdmissionDiagnosticsPayload.new
    allow(diagnostics).to receive(:as_json).and_return(
      active_consumers: [ { job_id: visible_job.id }, { job_id: hidden_job.id } ],
      recent_top_consumers: [], delayed_work: [], low_confidence_profiles: [], admission_overrides: []
    )
    allow(Admin::ResourceAdmissionDiagnosticsPayload).to receive(:new).and_return(diagnostics)

    described_class::ReadWorkflowTimelineTool.call(server_context: { chat_session: coworker_chat })
    allowed_ids = nil
    expect(Timeline::MacroQuery).to have_received(:call) { |args| allowed_ids = args.fetch(:allowed_job_ids).pluck(:id) }
    expect(allowed_ids).to contain_exactly(visible_job.id)
    expect(described_class::ReadWorkflowWaterfallTool.call(server_context: { chat_session: coworker_chat }, workflow_id: hidden_workflow.id)).to be_error
    expect(described_class::DiagnoseRunQueueTool.call(server_context: { chat_session: coworker_chat }, run_id: hidden_run.id)).to be_error

    admission = parsed(described_class::ReadAdmissionDiagnosticsTool.call(server_context: { chat_session: coworker_chat }))
    expect(admission.dig("data", "active_consumers")).to eq([ { "job_id" => visible_job.id } ])
  end

  it "delegates a visible queued Run to the existing queue diagnosis" do
    job = Factories.job_with_run(repository: repository)
    run = Factories.run(job: job)
    allow(RunQueueDiagnosis).to receive(:call).and_call_original
    allow(RunQueueDiagnosis).to receive(:call).with(run).and_return(kind: "ready_waiting_for_slot", details: {})

    response = described_class::DiagnoseRunQueueTool.call(server_context: { chat_session: admin_chat }, run_id: run.id)

    expect(parsed(response).dig("data", "diagnosis", "kind")).to eq("ready_waiting_for_slot")
  end

  %w[failed cancelled].each do |state|
    it "returns a non-empty waterfall for a #{state} workflow" do
      job = Factories.job_with_run(repository: repository)
      workflow = job.workflows.first
      workflow.update_columns(state: state)
      allow(WorkerTimeline).to receive(:enabled?).and_return(true)
      allow(Timeline::WorkflowWaterfallQuery).to receive(:call).and_call_original
      allow(Timeline::WorkflowWaterfallQuery).to receive(:call).with(hash_including(workflow_id: workflow.id))
        .and_return(workflow_id: workflow.id, steps: [ { id: 1, state: state } ])

      response = described_class::ReadWorkflowWaterfallTool.call(server_context: { chat_session: admin_chat }, workflow_id: workflow.id)

      expect(response).not_to be_error
      expect(parsed(response).dig("data", "steps")).to eq([ { "id" => 1, "state" => state, "runs" => [] } ])
    end
  end
end
