require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/monitor_tools"
require_relative "../../support/monitor_ui"

RSpec.describe "Monitor pending actions", :monitors do
  let(:admin) { tool_admin }
  let(:chat) { tool_chat }
  let(:target) { create_target }
  let(:monitor) { create_monitor_with_version(name: "pending", target: target, definition: Monitors::DefinitionValidator.new(target: target).call(definition).definition) }

  before { enable_monitors_plugin }

  def action_for(key, arguments)
    response, body = call_tool(key, arguments.symbolize_keys)
    expect(response.error?).to be(false), body.inspect
    ChatPendingAction.find(body.fetch("pending_action_id"))
  end

  it "registers one confirmation card per write tool, under the tool's name" do
    write_tools = Monitors::ChatToolSet::TOOL_CLASSES.select { |tool| tool.is_a?(Monitors::McpTools::WriteToolSupport) }
    keys = write_tools.map(&:tool_name)
    expect(keys).to include(*%w[monitor_create monitor_update monitor_pause monitor_resume monitor_run_now monitor_acknowledge monitor_investigate])
    keys.each do |key|
      expect(PendingActions.for(key)).to be < Syrus::Host::PendingActionBase
      expect(PendingActions.owning_plugin(key)).to eq("monitors")
      expect(ChatPendingAction::ACTIONS).to include(key)
    end
  end

  it "presents the card from the tool's summary and shows what the change did afterwards" do
    action = action_for("monitor_run_now", { "monitor_id" => monitor.id })
    command = PendingActions::MonitorRunNow.new(action)

    expect(command.presentation_label).to eq(action.payload.fetch("summary"))
    expect(command.execution_label).to eq("Run monitor...")

    run = command.execute

    expect(run).to be_a(Monitors::Run)
    expect(action.reload.payload["outcome"]).to eq("run_id" => run.id)
    expect(PendingActions::MonitorRunNow.preload_tool_card_outcomes([ action ])).to eq(action.id => { run_id: run.id })
  end

  it "requires its arguments and an administrator to run" do
    invalid = ChatPendingAction.new(chat_session: chat, action: "monitor_pause", payload: { "summary" => "x" })
    invalid.valid?
    expect(invalid.errors[:payload]).to be_present
    invalid.payload = invalid.payload.merge("arguments" => {})
    invalid.valid?
    expect(invalid.errors[:payload]).to be_empty

    action = action_for("monitor_run_now", { "monitor_id" => monitor.id })
    admin.update!(global_role: "user")
    action.reload
    expect { PendingActions::MonitorRunNow.new(action).execute }.to raise_error(ArgumentError, I18n.t!("monitors.refusals.administrator_required"))
    expect(Monitors::Run.count).to eq(0)
  end

  it "pausing a monitor cancels its runs after approval, and a confirmed resume turns it back on" do
    run = create_run(monitor)
    pause = action_for("monitor_pause", { "monitor_id" => monitor.id, "reason" => "freeze" })
    PendingActions::MonitorPause.new(pause).execute

    pending = monitor.versions.pending.last
    expect(monitor.reload.enabled?).to be(true)
    Monitors::RuleService.new.approve(pending, actor: admin)
    expect(monitor.reload.enabled?).to be(false)
    expect(run.reload.state).to eq("cancelled")

    PendingActions::MonitorResume.new(action_for("monitor_resume", { "monitor_id" => monitor.id })).execute
    expect(monitor.reload.enabled?).to be(true)
  end

  it "reports a refusal the rule service gives at confirmation time" do
    monitor.update!(alert_policy: "alert_only")
    confirm_failure(monitor)
    incident = monitor.incidents.sole
    action = action_for("monitor_acknowledge", { "incident_id" => incident.id, "reason" => "seen" })
    incident.destroy!

    expect { PendingActions::MonitorAcknowledge.new(action).execute }.to raise_error(ArgumentError, I18n.t!("monitors.refusals.incident_unknown"))
  end
end
