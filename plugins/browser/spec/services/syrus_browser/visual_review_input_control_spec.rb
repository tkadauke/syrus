require "rails_helper"

# Regression: a visual review started its own browser Runtime Session, and
# every browser input it then sent (fill, click, evaluate) was refused with
# lease_required. Its tool surface never offers runtime_acquire_control for
# browser sessions, so the reviewer gave up and submitted `skipped`.
RSpec.describe "Visual review input control of its own Runtime Session" do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job(repository: repository, user: user) }
  let(:run) { job.initial_run.tap { |value| value.step.update_column(:kind, "visual_review") } }
  let(:workspace) { Dir.mktmpdir("visual-review-input-control") }
  let!(:runtime_session) do
    RuntimeSession.create!(repository: repository, job: job, workflow: run.workflow, run: run,
      workspace_ref: workspace, provider_key: "browser", display_name: "Browser UI", state: "running", primary: true)
  end
  let(:browser_session) do
    instance_double(SyrusBrowser::Session,
      call_tool: { "result" => { "content" => [ { "type" => "text", "text" => "ok" } ] } }, close: nil)
  end
  let(:tool_set) { SyrusBrowser::McpToolSet.new }
  let(:context) { { run_id: run.id } }

  before do
    allow(Mcp::Tools).to receive(:run_from_context).with(context).and_return(run)
    allow_any_instance_of(SyrusBrowser::RuntimeSessionProvider).to receive(:session_live?).and_return(true)
    SyrusBrowser::SessionRegistry.session_factory = ->(_key) { browser_session }
  end

  after do
    SyrusBrowser::SessionRegistry.reset!
    FileUtils.remove_entry(workspace) if File.exist?(workspace)
  end

  def rejections
    JobLog.where(run_id: run.id, kind: RuntimeControlLease::AUDIT_KIND).where("chunk LIKE ?", "%action=input_rejected%")
  end

  it "lets the reviewer fill, click, and evaluate without acquiring a lease first" do
    fill = tool_set.handle("browser_fill", { "target" => "email", "text" => "demo@example.com" }, context)
    click = tool_set.handle("browser_click", { "target" => "submit" }, context)
    evaluate = tool_set.handle("browser_evaluate", { "function" => "() => document.title" }, context)

    expect([ fill, click, evaluate ]).to all(satisfy { |response| !response.error? })
    expect(browser_session).to have_received(:call_tool).with(name: "browser_click", arguments: { "target" => "submit" })
    expect(rejections).to be_empty
    expect(runtime_session.reload.active_agent_input_lease)
      .to have_attributes(owner_ref: "visual_review_run:#{run.id}")
  end

  it "still refuses the reviewer while an operator controls the session, and resumes after release" do
    operator = RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user",
      owner_ref: "operator:#{user.id}", mode: "input", reason: "operator took control")

    refused = tool_set.handle("browser_click", { "target" => "submit" }, context)

    expect(refused).to be_error
    expect(refused.content.first[:text]).to include("lease_required")
    expect(browser_session).not_to have_received(:call_tool)
    expect(rejections.count).to eq(1)
    expect(runtime_session.runtime_control_leases.active.held_by("agent")).to be_empty

    operator.release!

    expect(tool_set.handle("browser_click", { "target" => "submit" }, context)).not_to be_error
  end

  it "refuses the reviewer again after an operator takes control mid-review" do
    expect(tool_set.handle("browser_click", { "target" => "submit" }, context)).not_to be_error

    RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session, reason: "operator took control")
    RuntimeControlLease.acquire!(runtime_session: runtime_session, owner: "user",
      owner_ref: "operator:#{user.id}", mode: "input", reason: "operator took control")

    expect(tool_set.handle("browser_fill", { "target" => "email", "text" => "x" }, context)).to be_error
    expect(browser_session).not_to have_received(:call_tool).with(name: "browser_type", arguments: anything)
    expect(rejections.count).to eq(1)
  end
end
