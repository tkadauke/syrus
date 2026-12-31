require "rails_helper"

RSpec.describe SyrusDev::PermissionFactoryReset do
  let(:admin) { Factories.user(admin: true) }
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }

  before do
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  let(:descriptor) { SyrusDev::PermissionProvider.capability_descriptor("syrus_dev.logs/search@v1") }

  def custom_rule(subject_selector_type: "workflow_role", subject_selector_id: AgentRole::WORKFLOW_IMPLEMENT, subject_repository: repository)
    Permissions::Management.new(owner).ask!({
      "subject_selector_type" => subject_selector_type, "subject_selector_id" => subject_selector_id,
      "subject_repository_id" => subject_repository&.id, "capability" => descriptor.capability, "operation" => descriptor.operation
    }, actor: owner)
  end

  def temporary_lease(chat_session: nil)
    scope = chat_session ? { duration: :chat_session, chat_session: } : { duration: :job, job: Factories.job_record(user: owner, repository:) }
    Permissions::AuthorityGrant.issue!(
      **scope, descriptor:, owner:, actor: owner, role: AgentRole::WORKFLOW_IMPLEMENT,
      subject_selector_type: "workflow_role", subject_selector_id: AgentRole::WORKFLOW_IMPLEMENT,
      subject_repository: chat_session ? nil : repository, resource_scope: {}
    )
  end

  def pending_request(chat_session: nil)
    job = Factories.job_record(user: owner, repository:) unless chat_session
    context = McpToolContext.new(surface: chat_session ? :chat : :run, role: AgentRole::WORKFLOW_IMPLEMENT,
      user: owner, repository:, job:, chat_session:)
    request = Permissions::AuthorizationRequest.new(context:, descriptor:, arguments: {}, force_request: true).call.request
    request.checkpoint_authorization!
    request
  end

  it "previews and transactionally resets a repository without deleting audit history", :all_profile_subjects do
    rule = custom_rule
    lease = temporary_lease
    request = pending_request
    approved_item = request.authorization_items.sole
    approved_item.decide!("approved", principal: admin, duration: "invocation", resulting_authority: rule)
    invocation = AuthorizedInvocation.issue!(
      pending_action_item: approved_item, authority: rule, tool_name: "read_syrus_logs"
    )
    pending_item = request.authorization_items.create!(
      kind: "capability_possession", capability: descriptor.capability, resource_type: "none",
      resource_scope: {}, normalized_arguments: {}, effects: [], policy_chain: [], decisive_rule: {},
      requested_durations: [ "invocation" ]
    )
    service = described_class.new(scope_type: "repository", scope_id: repository.id, initiated_by: admin)
    preview = service.preview

    expect(preview.counts).to include(
      "rules" => 1, "leases" => 1, "authorized_invocations" => 1,
      "pending_requests" => 1, "resumptions" => 1,
      "profile_selections" => 0
    )

    result = service.confirm!(confirmation_digest: preview.confirmation_digest)

    expect(result).to be_changed
    expect(rule.reload).to have_attributes(revoked_by_user: admin)
    events = rule.audit_events.order(:id).pluck(:event_type)
    expect(events).to include("created", "revoked")
    expect(events.index("created")).to be < events.index("revoked")
    expect(lease.reload).to have_attributes(revoked_by_user: admin)
    expect(invocation.reload).to have_attributes(state: "invalidated")
    expect(request.reload).to have_attributes(state: "cancelled", checkpoint_state: "cancelled")
    expect(approved_item.reload).to be_approved
    expect(pending_item.reload).to be_non_actionable
    expect(result.record).to have_attributes(
      initiated_by_user: admin, scope_type: "repository", scope_id: repository.id.to_s,
      default_version: "permissions-factory@v1", outcome: "succeeded"
    )
    expect(Repository.exists?(repository.id)).to be(true)
    expect(User.exists?(owner.id)).to be(true)
    management = Permissions::Management.new(owner)
    expect(described_class::PROFILE_SUBJECTS).to include("interactive_chat", "coding_chat", "local_chat")
    profiles = described_class::PROFILE_SUBJECTS.map { |subject| management.current_profile(subject_selector_type: subject) }
    expect(profiles).to all(eq("ask_on_first_use@v1"))
  end

  it "is idempotent once factory defaults are installed" do
    service = described_class.new(scope_type: "user", scope_id: owner.id, initiated_by: admin)
    first = service.preview
    service.confirm!(confirmation_digest: first.confirmation_digest)
    second = service.preview

    expect(second.counts.values_at("rules", "leases", "pending_requests", "resumptions", "profile_selections", "factory_rules_to_create"))
      .to all(eq(0))
    expect(service.confirm!(confirmation_digest: second.confirmation_digest)).not_to be_changed
    expect(Permissions::Management.new(owner).current_profile(subject_selector_type: "interactive_chat"))
      .to eq("ask_on_first_use@v1")
  end

  it "builds each factory profile plan once per preview" do
    service = described_class.new(scope_type: "user", scope_id: owner.id, initiated_by: admin)

    # Planning is a host operation. Track duplicate work per subject across all managers.
    planned = []
    allow(Syrus::Host::PermissionManagement).to receive(:new).and_wrap_original do |build, user|
      build.call(user).tap do |manager|
        allow(manager).to receive(:profile_plan).and_wrap_original do |plan, **options|
          planned << options.fetch(:subject_selector_type) if user == owner
          plan.call(**options)
        end
      end
    end

    expect(service.preview.counts.fetch("factory_rules_to_create")).to be_positive
    expect(planned).to match_array(described_class::PROFILE_SUBJECTS)
  end

  it "rejects stale confirmation and records the failed outcome without changing authority" do
    rule = custom_rule
    service = described_class.new(scope_type: "user", scope_id: owner.id, initiated_by: admin)
    preview = service.preview
    custom_rule
    expect(service.preview.confirmation_digest).not_to eq(preview.confirmation_digest)

    expect { service.confirm!(confirmation_digest: preview.confirmation_digest) }
      .to raise_error(ArgumentError)
    expect(rule.reload.revoked_at).to be_nil
    expect(SyrusDev::PermissionFactoryResetRecord.last).to have_attributes(outcome: "failed", initiated_by_user: admin)
  end

  it "rejects stale confirmation when affected records change without changing counts" do
    rule = custom_rule
    service = described_class.new(scope_type: "user", scope_id: owner.id, initiated_by: admin)
    preview = service.preview
    rule.revise!(actor: admin, policy: "deny")

    current = service.preview
    expect(current.counts).to eq(preview.counts)
    expect(current.confirmation_digest).not_to eq(preview.confirmation_digest)
    expect { service.confirm!(confirmation_digest: preview.confirmation_digest) }
      .to raise_error(ArgumentError)
    expect(rule.reload).to have_attributes(policy: "deny", revoked_at: nil)
  end

  it "replaces factory rules whose contents have drifted" do
    service = described_class.new(scope_type: "user", scope_id: owner.id, initiated_by: admin)
    initial = service.preview
    service.confirm!(confirmation_digest: initial.confirmation_digest)
    drifted = PermissionRule.active.find_by!(
      owner_user: owner,
      subject_selector_type: "interactive_chat",
      source: "permission_profile:ask_on_first_use@v1"
    )
    drifted.revise!(actor: admin, policy: drifted.policy == "allow" ? "deny" : "allow")

    preview = service.preview
    expect(preview.counts.fetch("factory_rules_to_create")).to be_positive

    service.confirm!(confirmation_digest: preview.confirmation_digest)

    expect(drifted.reload).to be_revoked_at
    expect(Permissions::Management.new(owner).current_profile(subject_selector_type: "interactive_chat"))
      .to eq("ask_on_first_use@v1")
  end

  it "resets a chat's leases and requests and reapplies its owner's profile" do
    chat = ChatSession.create!(user: owner, repository: repository)
    lease = temporary_lease(chat_session: chat)
    request = pending_request(chat_session: chat)
    service = described_class.new(scope_type: "chat", scope_id: chat.id, initiated_by: admin)

    preview = service.preview
    expect(preview.counts).to include("leases" => 1, "pending_requests" => 1, "resumptions" => 1)
    service.confirm!(confirmation_digest: preview.confirmation_digest)

    expect(lease.reload).to have_attributes(revoked_by_user: admin)
    expect(request.reload).to have_attributes(state: "cancelled", checkpoint_state: "cancelled")
    expect(Permissions::Management.new(owner).current_profile(subject_selector_type: "interactive_chat"))
      .to eq("ask_on_first_use@v1")
  end

  it "resets rules for a GlobalID actor and reapplies the actor owner's profile" do
    rule = custom_rule(
      subject_selector_type: "agent", subject_selector_id: owner.id.to_s,
      subject_repository: nil
    )
    other_owner = Factories.user
    unrelated = Permissions::Management.new(other_owner).ask!({
      "subject_selector_type" => "agent", "subject_selector_id" => owner.id.to_s,
      "capability" => descriptor.capability, "operation" => descriptor.operation
    }, actor: other_owner)
    service = described_class.new(
      scope_type: "actor", scope_id: owner.to_global_id.to_s, initiated_by: admin
    )

    preview = service.preview
    expect(preview.counts.fetch("rules")).to eq(1)
    service.confirm!(confirmation_digest: preview.confirmation_digest)

    expect(rule.reload).to have_attributes(revoked_by_user: admin)
    expect(unrelated.reload.revoked_at).to be_nil
    expect(Permissions::Management.new(owner).current_profile(subject_selector_type: "interactive_chat"))
      .to eq("ask_on_first_use@v1")
  end

  it "resets the whole instance" do
    rule = custom_rule
    service = described_class.new(scope_type: "instance", initiated_by: admin)

    preview = service.preview
    expect(preview).to have_attributes(scope_type: "instance", scope_id: nil)
    expect(preview.counts.fetch("rules")).to eq(1)
    service.confirm!(confirmation_digest: preview.confirmation_digest)

    expect(rule.reload).to have_attributes(revoked_by_user: admin)
    expect(Permissions::Management.new(owner).current_profile(subject_selector_type: "interactive_chat"))
      .to eq("ask_on_first_use@v1")
  end

  it "validates scope identifiers" do
    expect { described_class.new(scope_type: "chat", initiated_by: admin) }
      .to raise_error(ArgumentError)
    expect { described_class.new(scope_type: "instance", scope_id: owner.id, initiated_by: admin) }
      .to raise_error(ArgumentError)
  end

  it "is unavailable when the development plugin is disabled" do
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: false)

    expect { described_class.new(scope_type: "instance", initiated_by: admin) }
      .to raise_error(ArgumentError)
  end
end
