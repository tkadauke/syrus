require "rails_helper"

RSpec.describe Permissions::ScheduledAuthorization, :ci_only do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, kind: "cron", scheduled_task_id: 41, issue_number: nil) }
  let(:run) { Factories.run(job:, user:) }
  let(:context) { McpToolContext.from_run(run) }
  let(:descriptor) do
    Permissions::CapabilityDescriptorAdapter.for_registry_entry(
      tool_name: "write_external_record", capability: "records.write", mutation: true,
      required_roles: [ context.role ]
    )
  end
  let(:tool) do
    value = descriptor
    Class.new do
      def self.tool_name = "write_external_record"
    end.tap { |klass| klass.define_singleton_method(:capability_descriptor) { value } }
  end

  it "creates a checkpointed request and associates it with the scheduled Job" do
    result = described_class.route(tool:, context:, arguments: { record_id: 7 })

    expect(result).to be_created
    expect(result.request).to have_attributes(
      origin: run, checkpoint_state: "waiting", action: "authorized_tool_call",
      payload: include("tool_name" => "write_external_record", "arguments" => { "record_id" => 7 }, "run_id" => run.id)
    )
    expect(job.reload.related_authorization_requests).to contain_exactly(result.request)
  end

  it "issues the exact invocation and queues execution when approved" do
    request = described_class.route(tool:, context:, arguments: { record_id: 7 }).request
    # This tool carries its own descriptor and is not in the static registry,
    # which is the shape of a plugin-provided workflow tool -- so it reaches
    # the resolver the way one does, rather than by standing in for a registry
    # entry whose fields the surface filter also reads.
    allow(Mcp::Sidecar).to receive(:plugin_workflow_tools_for).and_return([ tool ])
    allow(ChatPendingActionConfirmationJob).to receive(:perform_later)

    result = Permissions::AuthorizationDecision.new(
      request:, item: request.authorization_items.sole, user:
    ).call(decision: "approved")

    expect(result.execution_enqueued).to be(true)
    expect(request.reload).to be_confirming
    expect(request.authorization_items.sole.authorized_invocation).to have_attributes(
      tool_name: "write_external_record",
      invocation_fingerprint: request.authorization_items.sole.invocation_fingerprint
    )
    expect(ChatPendingActionConfirmationJob).to have_received(:perform_later).with(request.id)
  end

  describe "remembering a scheduled read" do
    let(:run) do
      workflow = job.workflows.create!(trigger_kind: "initial", state: "running")
      step = workflow.steps.create!(kind: "implement", position: 0, state: "running")
      Factories.run(job:, user: job.user, step:, state: "running", started_at: Time.current)
    end
    let(:scope_options) { { resource_scope: { type: :none } } }
    let(:descriptor) do
      Permissions::CapabilityDescriptor.new(
        capability: "records.read@v2", operation: "records.read/list_records@v3",
        capability_aliases: [ "records.read@v1" ], operation_aliases: [ "records.read/list_records@v1" ],
        effects: [ :local_read ], risk: :low, requestable_roles: [ context.role ],
        defaults: { context.role => :ask }, maximum_autonomy: :permanent,
        authority_durations: %i[invocation job permanent], **scope_options,
        classifier: ->(_) { { operation: "records.read/list_records@v3", confidence: :certain } },
        fingerprint_normalizer: ->(args) { args.stringify_keys }, redactor: ->(args) { args.stringify_keys }
      )
    end
    let(:tool) do
      value = descriptor
      reader = Class.new do
        def self.tool_name = "list_records"
        def self.call(page:, server_context:) = Mcp::Tools.success(delivered_page: page)
      end
      reader.define_singleton_method(:capability_descriptor) { value }
      Mcp::Sidecar.authorize_tool(reader)
    end

    before do
      allow(Permissions::Catalog).to receive(:descriptors).and_return([ descriptor ])
      allow(Mcp::Sidecar).to receive(:plugin_workflow_tools_for).and_return([ tool ])
      allow(ChatPendingActionConfirmationJob).to receive(:perform_later)
    end

    def queue_page(page, actor: context)
      described_class.route(tool:, context: actor, arguments: { page: }).request
    end

    def remember_job(source)
      item = source.authorization_items.sole
      option = Permissions::SmartDecision.new(request: source, item:, user:).options.find do |choice|
        choice[:duration] == "job" && choice[:breadth] == "tool"
      end
      expect(option).to include(draft: include(job_id: job.id, capability: descriptor.capability, operation: descriptor.operation))
      draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "job")
      expect(draft.preview).to be_valid
      expect(draft.additional_matches(source)).to eq(1)
      Permissions::AuthorizationDecision.new(request: source, item:, user:).call(
        decision: "approved", smart: option.slice(:duration, :breadth, :digest))
    end

    it "claims and delivers each approved page once within the scheduled Job" do
      source = queue_page(1)
      step = run.workflow.steps.create!(kind: "implement", position: 1, state: "running")
      sibling_run = Factories.run(job:, user: job.user, step:, state: "running", started_at: Time.current)
      sibling = queue_page(2, actor: McpToolContext.from_run(sibling_run))
      other_job = Factories.job_record(user:, repository:, kind: "cron", scheduled_task_id: 41, issue_number: nil)
      outside = queue_page(3, actor: McpToolContext.from_run(Factories.run(job: other_job, user:)))
      groups = Permissions::RequestGroups.new.group([ source, sibling, outside ])
      expect(groups.map { |members| members.map(&:id) }).to eq([ [ source.id, sibling.id, outside.id ] ])
      expect(remember_job(source).additional_resolved).to eq(1)
      lease = source.authorization_items.sole.reload.resulting_authority
      [ sibling, source ].each do |record|
        expect(record.reload.execute_confirmation!(raise_on_error: true)).to be_truthy
        expect(record.reload.checkpoint_state).to eq("resuming")
        expect(JSON.parse(record.payload.fetch("tool_result"))).to eq("delivered_page" => record.payload.dig("arguments", "page"))
        expect(record.authorization_items.sole.authorized_invocation).to be_succeeded
        expect(record.execute_confirmation!).to be_falsey
      end
      expect(lease.reload.used_count).to eq(2)
      expect(outside.reload).to be_pending
      expect(described_class.route(tool:, context:, arguments: { page: 4 })).to be_nil
    end

    it "refuses a reserved page when the Run is cancelled while the Job stays open" do
      source, sibling = queue_page(1), queue_page(2)
      remember_job(source)
      run.cancel_without_step_cascade!
      expect(run.reload).to be_cancelled
      expect(Job::TERMINAL_STATES).not_to include(job.reload.state)
      expect(sibling.reload.execute_confirmation!).to be_falsey
      expect(sibling.authorization_items.sole.authorized_invocation).to be_non_resumable
      expect(sibling.reload.payload).not_to have_key("tool_result")
    end

    it "delivers two distinct results from one Run once even when confirmations finish in reverse order" do
      source, sibling = queue_page(1), queue_page(2)
      remember_job(source)
      [ sibling, source ].each { |request| request.reload.execute_confirmation!(raise_on_error: true) }

      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(true)
      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(false)
      results = run.reload.prompt.split("\n\n").filter_map { |part| JSON.parse(part) if part.start_with?("{") }
      expect(results.map { |entry| entry.fetch("checkpoint") }).to contain_exactly(
        source.reload.checkpoint_payload, sibling.reload.checkpoint_payload
      )
      results.each do |entry|
        expect(JSON.parse(entry.fetch("tool_result"))).to eq("delivered_page" => entry.dig("checkpoint", "arguments", "page"))
      end
      expect([ source, sibling ].map(&:checkpoint_state)).to all(eq("resumed"))
    end

    it "recovers both unstaged results from their own requests after an upgrade" do
      source, sibling = queue_page(1), queue_page(2)
      remember_job(source)
      expected = [ source, sibling ].map do |request|
        checkpoint = request.reload.checkpoint_payload
        request.execute_confirmation!(raise_on_error: true)
        # Older workers stored each tool result but only the last prompt on the Run.
        request.reload.update!(checkpoint_payload: checkpoint)
        AuthorizationContinuations::Payload.approved(checkpoint:, tool_result: request.payload.fetch("tool_result"))
      end
      run.update!(prompt: Prompts::AuthorizationContinuation.new(expected.last).to_s)

      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(true)
      results = run.reload.prompt.split("\n\n").filter_map { |part| JSON.parse(part) if part.start_with?("{") }
      expect(results).to match_array(expected)
      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(false)
      [ source, sibling ].each do |request|
        expect(request.reload.checkpoint_state).to eq("resumed")
        expect(request.transitions.where(event_type: "checkpoint_state_changed", to_state: "resumed").count).to eq(1)
      end
    end

    it "leaves an unstaged checkpoint with no identifiable result retryable" do
      request = queue_page(1)
      request.begin_authorization_resume!
      run.update!(prompt: "unrelated result")

      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(false)
      expect(request.reload.checkpoint_state).to eq("resume_failed")
      expect(run.reload.prompt).to eq("unrelated result")
      AuthorizationContinuations::Coordinator.call(request:, outcome: :approved, tool_result: "recovered")
      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(true)
      expect(run.reload.prompt).to include("recovered")
      expect(run.prompt).not_to include("unrelated result")
    end

    it "resumes each denied checkpoint without executing a tool" do
      requests = [ queue_page(1), queue_page(2) ]
      requests.each do |request|
        Permissions::AuthorizationDecision.new(request:, item: request.authorization_items.sole, user:).call(decision: "denied")
      end
      expect(AuthorizationContinuations::RunOrigin.claim!(run)).to be(true)
      requests.each do |request|
        expect(request.reload).to have_attributes(state: "rejected", checkpoint_state: "resumed")
        expect(request.authorization_items.sole.authorized_invocation).to be_nil
        expect(run.reload.prompt).to include(request.checkpoint_payload.fetch("invocation_fingerprint"))
      end
      expect(run.prompt.scan("authorization_denied").size).to eq(2)
      expect(run).not_to be_waiting_for_permission
    end

    context "with a resource selected by the call" do
      let(:scope_options) do
        { resource_scope: { type: :collection },
          resource_scope_resolver: ->(args) { { collection: args.fetch(:collection) } } }
      end

      it "keeps distinct collections separate in the group and Job estimate" do
        source, other = %w[public private].map do |collection|
          described_class.route(tool:, context:, arguments: { collection:, page: 1 }).request
        end
        item = source.authorization_items.sole
        expect(item.resource_scope).to eq("collection" => "public")
        expect(Permissions::RequestGroups.new.group([ source, other ]).map(&:size)).to eq([ 1, 1 ])
        draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "job")
        expect(draft.preview).to be_valid
        expect(draft.additional_matches(source)).to eq(0)
      end
    end

    it "dispatches an individual approval without asking again or approving the next page" do
      request = queue_page(1)
      Permissions::AuthorizationDecision.new(request:, item: request.authorization_items.sole, user:).call(decision: "approved")
      expect(request.reload.execute_confirmation!(raise_on_error: true)).to be_truthy
      expect(JSON.parse(request.reload.payload.fetch("tool_result"))).to eq("delivered_page" => 1)
      expect(queue_page(2)).to be_pending
    end

    it "applies a repository denial only to runs in the selected repository" do
      Permissions::Management.new(user).deny!({
        "subject_selector_type" => "repository_role", "subject_selector_id" => context.role,
        "subject_repository_id" => repository.id,
        "capability" => descriptor.capability, "operation" => descriptor.operation
      }, actor: user)
      expect(described_class.route(tool:, context:, arguments: { page: 1 }).status).to eq(:policy_denied)
      other = Factories.job_record(user:, repository: Factories.repository(user:), kind: "cron", scheduled_task_id: 42, issue_number: nil)
      expect(queue_page(1, actor: McpToolContext.from_run(Factories.run(job: other, user:)))).to be_pending
    end

    it "honors earlier identifiers and workflow-wide denials at routing and repository preview" do
      source = queue_page(1)
      PermissionRule.create!(
        owner_user: user, created_by_user: user, updated_by_user: user,
        subject_selector_type: "workflow_role", subject_selector_id: context.role, subject_role_keys: [],
        capability: "records.read@v1", operation: "records.read/list_records@v1",
        resource_type: "none", resource_scope: {}, constraints: {}, provenance: {},
        policy: "deny", policy_layer: "agent", source: "operator"
      )
      expect(described_class.route(tool:, context:, arguments: { page: 2 }).status).to eq(:policy_denied)
      expect(Permissions::SmartDecision.new(request: source, item: source.authorization_items.sole, user:).options).to be_empty
    end

    it "keeps a workflow-wide denial effective when a repository lease was already reserved" do
      source, sibling = queue_page(1), queue_page(2)
      remember_job(source)
      Permissions::Management.new(user).deny!({
        "subject_selector_type" => "workflow_role", "subject_selector_id" => context.role,
        "capability" => descriptor.capability, "operation" => descriptor.operation
      }, actor: user)
      expect(sibling.reload.execute_confirmation!).to be_falsey
      expect(sibling.authorization_items.sole.authorized_invocation).to be_invalidated
    end
  end

  it "reuses an equivalent request for a later scheduled fire without checkpointing it" do
    first = described_class.route(tool:, context:, arguments: { record_id: 7 })
    later_job = Factories.job_record(user:, repository:, kind: "cron", scheduled_task_id: 41, issue_number: nil)
    later_run = Factories.run(job: later_job, user:)

    result = described_class.route(tool:, context: McpToolContext.from_run(later_run), arguments: { record_id: 7 })

    expect(result).to be_reused
    expect(result.request).to eq(first.request)
    expect(later_run.reload.authorization_requests).to be_empty
    expect(later_job.reload.related_authorization_requests).to contain_exactly(first.request)
  end

  it "does not reuse an equivalent request from another repository" do
    first = described_class.route(tool:, context:, arguments: { record_id: 7 })
    other_repository = Factories.repository(user:)
    other_job = Factories.job_record(user:, repository: other_repository, kind: "cron", scheduled_task_id: 41, issue_number: nil)
    other_run = Factories.run(job: other_job, user:)

    result = described_class.route(tool:, context: McpToolContext.from_run(other_run), arguments: { record_id: 7 })

    expect(result).to be_created
    expect(result.request).not_to eq(first.request)
    expect(result.request.repository).to eq(other_repository)
    expect(other_job.reload.related_authorization_requests).to contain_exactly(result.request)
  end

  it "blocks a scheduled invocation when policy denies it" do
    denied_descriptor = Permissions::CapabilityDescriptor.new(**descriptor.to_h.merge(defaults: { context.role => :deny }))
    allow(tool).to receive(:capability_descriptor).and_return(denied_descriptor)

    result = described_class.route(tool:, context:, arguments: { record_id: 7 })

    expect(result.status).to eq(:policy_denied)
    expect(result.request).to be_nil
    expect(ChatPendingAction.where(request_kind: "authorization_request")).to be_empty
  end
end
