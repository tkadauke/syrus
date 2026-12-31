require "rails_helper"
require_relative "../../support/active_coworker_environment"

RSpec.describe Coworkers::ChatTurnLifecycle do
  include ActiveCoworkerEnvironment

  let(:base) { active_base }
  let(:environment) { Coworkers::Environment.create!(coworker:, state: "active") }

  def publish_revision(number)
    image = publish_environment(base)
    revision = environment.revisions.create!(number:, state: "active", runtime_image: image, base_release: base,
      source_digest: "sha256:#{Digest::SHA256.hexdigest(image.source_ref)}", runtime_abi: base.runtime_abi, compat_min: base.runtime_abi, compat_max: base.runtime_abi)
    activate_environment_revision(environment, revision)
  end

  def failed_result(process_id)
    AgentInvocation::Result.new(turns: 0, exit_status: 1, timed_out: false, is_error: true,
      outcome: "error", final_text: nil, session_id: nil, spawned_process_id: process_id)
  end

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:chat) { ChatSession.create!(user:, repository:) }
  let(:message) { chat.messages.create!(role: "user", content: { "text" => "hello" }) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya", workspace_repo: repository.remote_url)
  end
  let(:scope) { Syrus::EffectScope.new(label: "coworker chat turn lifecycle spec") }

  before do
    Coworkers::ChatExtension.install_into(scope)
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    Feature.create!(slug: "coworker_custom_environments", category: "Labs", name: "Custom environments",
      enabled: true, experimental: true)
    allow(AppSetting).to receive(:beta_mode_enabled?).and_return(true)
    allow(Syrus::Host::RuntimeImages).to receive(:current_launch_contract?).and_return(true)
  end

  after { scope.dispose }

  it "rejects a turn after archival wins the operation lock" do
    coworker.update!(state: "archived")
    lifecycle = described_class.new(chat_session: chat, user_message: message)

    expect(lifecycle.admission).to eq(
      outcome: "coworker_inactive",
      message: I18n.t("api.coworkers.chat_inactive", locale: user.locale)
    )
  end

  it "owns the coworker turn context, admission, workspace isolation, and lock" do
    base
    allow(Coworkers::OperationLock).to receive(:with).and_call_original

    lifecycle = described_class.new(chat_session: chat, user_message: message)

    expect(described_class).to be_applies_to(chat_session: chat, user_message: message)
    expect(lifecycle.admission).to eq({})
    expect(lifecycle.context).to eq(chat)
    expect(lifecycle).to be_isolated_workspace
    expect(lifecycle.synchronize { :ran }).to eq(:ran)
    expect(Coworkers::OperationLock).to have_received(:with).with(coworker, hash_including(wait: 30.minutes.to_i))
  end

  # Regression: a coworker holding a MySQL or Kubernetes grant could only run
  # on a worker advertising a confined-coworker runtime, so granting one
  # refused every later turn of that coworker on an instance with no such
  # worker. A coworker uses tools exactly as any chat does, under its own
  # permission rules.
  it "admits a turn for a coworker holding a database grant with no confined worker online" do
    base
    PermissionRule.create!(
      owner_user: user, created_by_user: user, updated_by_user: user,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s, subject_role_keys: [],
      capability: "mysql.read@v1", operation: "read", resource_type: "mysql_connection", resource_scope: {},
      constraints: {}, policy: "allow", policy_layer: "agent", source: "operator",
      provenance: { authority_duration: "permanent" }
    )

    lifecycle = described_class.new(chat_session: chat, user_message: message)

    expect(lifecycle.admission).to eq({})
    expect(lifecycle.execution_workload_policy(nil).runtime_image_digest).to eq(base.digest)
  end

  it "pins one immutable activation at admission even when publication advances concurrently" do
    first = publish_revision(1)
    lifecycle = described_class.new(chat_session: chat, user_message: message)

    expect(lifecycle.admission).to eq({})
    replacement = publish_revision(2)
    expect(replacement.image_digest).not_to eq(first.image_digest)
    policy = lifecycle.execution_workload_policy(nil)

    expect(policy.runtime_image).to eq(first.runtime_image)
    expect(policy.runtime_image_digest).to eq(first.image_digest)
    expect(policy).to be_fail_closed
    lifecycle.turn_started!
    expect(Coworkers::TurnEnvironmentBinding.find_by!(user_message: message).environment_activation_id).to eq(first.id)
  end

  it "records the resolved environment after the turn is claimed" do
    lifecycle = described_class.new(chat_session: chat, user_message: message)

    base
    expect(lifecycle.admission).to eq({})
    expect(Coworkers::TurnEnvironmentBinding.where(user_message: message)).to be_empty
    lifecycle.turn_started!

    expect(Coworkers::TurnEnvironmentBinding.find_by!(user_message: message)).to have_attributes(chat_session: chat, image_digest: base.digest)
  end

  it "does not persist when environment admission is unavailable" do
    lifecycle = described_class.new(chat_session: chat, user_message: message)

    expect(lifecycle.admission).to include(outcome: "environment_incompatible")
    expect { lifecycle.turn_started! }.not_to raise_error
    expect(Coworkers::TurnEnvironmentBinding.where(user_message: message)).to be_empty
  end

  it "counts only failures that occur before the agent process starts" do
    activation = publish_revision(1)
    lifecycle = described_class.new(chat_session: chat, user_message: message)
    expect(lifecycle.admission).to eq({})

    lifecycle.after_execution(result: failed_result(nil))
    lifecycle.after_execution(result: failed_result(99))
    lifecycle.after_execution(exception: ActiveRecord::Deadlocked.new("late persistence failure"))

    expect(activation.reload.launch_failure_count).to eq(1)
    audit = RuntimeImageAuditEvent.where(event_type: "coworker_environment.launch_failed", runtime_image_id: activation.runtime_image_id).sole
    expect(audit.details).to include("code" => "agent_process_not_started")
  end

  it "does not count a late exception after an agent process started" do
    activation = publish_revision(1)
    lifecycle = described_class.new(chat_session: chat, user_message: message)
    expect(lifecycle.admission).to eq({})
    result = failed_result(99)

    lifecycle.after_execution(result: result)
    lifecycle.after_execution(result: result, exception: ActiveRecord::Deadlocked.new("late persistence failure"))

    expect(activation.reload.launch_failure_count).to eq(0)
  end
end
