require "rails_helper"

RSpec.describe PendingActions::CoworkerEnvironmentAction do
  let(:admin) { Factories.user(admin: true) }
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

  def invocation(key, revision_id: revision.id, reason: "repair inconsistent pointers")
    PendingActions::ApiInvocation.new(action_key: key, user: admin, reason:,
      payload: { environment_id: environment.id, revision_id: })
  end

  it "requires an audit reason" do
    expect { invocation("reset_coworker_environment", revision_id: nil, reason: "").call }
      .to raise_error(ActiveRecord::RecordInvalid)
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
      .to raise_error(ArgumentError, /active revision/)
  end
end
