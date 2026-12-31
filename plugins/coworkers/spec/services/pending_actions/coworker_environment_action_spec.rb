require "rails_helper"

RSpec.describe PendingActions::CoworkerEnvironmentAction do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:owner) { Factories.user }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Repair", handle: "environment-repair-actions",
                                workspace_repo: "https://github.com/acme/repair.git")
  end
  let(:environment) { Coworkers::Environment.create!(coworker:, state: "active") }
  let!(:revision) do
    environment.revisions.create!(number: 1, state: "active", source_digest: "sha256:#{'a' * 64}").tap do |record|
      environment.update!(active_revision: record)
    end
  end

  before { PluginRecord.find_by!(name: "coworkers").update!(enabled: true) }

  # One class per file, autoloaded from its key: every supported key must name
  # an administrator environment action registered under that key, so the
  # endpoint's supports_action? and the registry cannot drift apart.
  it "resolves every supported action key to its administrator environment action" do
    described_class::ACTION_KEYS.each do |key|
      klass = PendingActions.for(key)

      expect(klass).to be < described_class
      expect(klass.action_key).to eq(key)
      expect(klass).to be_admin_only
    end
  end

  def invocation(key, revision_id: revision.id, reason: "repair inconsistent pointers")
    PendingActions::ApiInvocation.new(action_key: key, user: admin, reason:,
      payload: { environment_id: environment.id, revision_id: })
  end

  it "resolves every supported key to its own action class through the registry" do
    described_class::ACTION_KEYS.each do |key|
      klass = PendingActions.for(key)
      expect(klass).to be < described_class
      expect(klass.action_key).to eq(key)
    end
  end

  it "requires an audit reason" do
    expect { invocation("reset_coworker_environment", revision_id: nil, reason: "").call }
      .to raise_error(ActiveRecord::RecordInvalid)
  end

  it "bounds audit reasons before recording or executing an action" do
    oversized = invocation("reset_coworker_environment", revision_id: nil,
      reason: "x" * (described_class::REASON_MAX_LENGTH + 1))
    expect { oversized.call }.to raise_error(ActiveRecord::RecordInvalid)

    expect(oversized.errors[:reason]).to be_present
    expect(environment.reload).to have_attributes(state: "active", active_revision_id: revision.id)
    expect(AdminAction.where(user: admin)).to be_empty
  end

  it "keeps reset and reconciliation available while the feature gate is disabled" do
    expect { invocation("reset_coworker_environment", revision_id: nil).call }
      .to change { environment.reload.state }.from("active").to("draft")

    expect { invocation("reconcile_coworker_environment", revision_id: nil).call }.not_to raise_error
    expect(AdminAction.where(user: admin).pluck(:action)).to include(
      "pending_action_reset_coworker_environment", "pending_action_reconcile_coworker_environment"
    )
  end

  it "revalidates the target revision when execution starts" do
    other = environment.revisions.create!(number: 2, source_digest: "sha256:#{'b' * 64}")
    expect { invocation("terminate_coworker_environment_executions", revision_id: other.id).call }
      .to raise_error(ArgumentError)
    expect(environment.reload.active_revision).to eq(revision)
    expect(AdminAction.where(user: admin)).to be_empty
  end

  it "approves publication through administrator authority" do
    risk = instance_double(Coworkers::EnvironmentPublicationRisk::Result)
    authority = instance_double(Coworkers::EnvironmentPublicationAuthority::Result)
    lifecycle = instance_double(Coworkers::EnvironmentLifecycle)
    revision.update!(state: "candidate")
    environment.update!(state: "candidate", active_revision: nil, candidate_revision: revision)
    allow(Feature).to receive(:coworker_custom_environments_enabled?).and_return(true)
    allow(Coworkers::EnvironmentTools::RequestPublication).to receive(:publication_risk).with(environment, revision).and_return(risk)
    allow(Coworkers::EnvironmentPublicationAuthority).to receive(:administrator_approval)
      .with(user: admin, owner:, coworker:, environment:, revision:, risk:, reason: "approve verified candidate")
      .and_return(authority)
    allow(Coworkers::EnvironmentLifecycle).to receive(:new).with(environment).and_return(lifecycle)
    allow(lifecycle).to receive(:publish!).with(revision, actor: "administrator:#{admin.id}", authority:).and_return(revision)

    expect { invocation("approve_coworker_environment_publication", reason: "approve verified candidate").call }
      .to change { AdminAction.where(user: admin).count }.by(1)
  end

  it "denies only a live candidate revision" do
    revision.update!(state: "candidate")
    environment.update!(state: "candidate", active_revision: nil, candidate_revision: revision)
    allow(Feature).to receive(:coworker_custom_environments_enabled?).and_return(true)

    expect { invocation("deny_coworker_environment_publication", reason: "candidate violates policy").call }
      .to change { revision.reload.state }.from("candidate").to("rejected")
    audit = AdminAction.find_by!(user: admin, action: "pending_action_deny_coworker_environment_publication")
    expect(audit.params.fetch("result")).to eq("type" => "Coworkers::EnvironmentRevision", "id" => revision.id)

    audit = AdminAction.find_by!(user: admin, action: "pending_action_deny_coworker_environment_publication")
    expect(audit.params.fetch("result")).to eq("type" => revision.class.name, "id" => revision.id)

    expect {
      invocation("deny_coworker_environment_publication", reason: "deny stale candidate").call
    }.to raise_error(ArgumentError)
    expect(revision.reload).to be_rejected
  end
end
