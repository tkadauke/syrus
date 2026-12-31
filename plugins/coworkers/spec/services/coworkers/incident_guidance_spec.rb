require "rails_helper"

# A coworker's background run and its review of a Job's work both receive
# incident history through the host's ecosystem hooks, under the coworker's own
# incident grant rather than its owner's access.
RSpec.describe "Coworker incident guidance" do
  let(:owner) { Factories.user(admin: false) }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) { Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-incidents", workspace_repo: repository.remote_url) }
  let(:main_chat) { ChatSession.create!(user: owner, repository: repository, title: "Maya") }
  let(:job) do
    Job.create!(user: owner, repository: repository, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "Backpressure grows in the queue", issue_body: "Check the queue.")
  end
  let(:workspace) { instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/workspace"), base_ref: "origin/main") }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
    Coworkers::Chat.create!(coworker: coworker, chat_session: main_chat, role: "main")
    ref = "#{repository.id}:app/queue.rb"
    incident = Incidents::Incident.create!(title: "Queue stalled", impact: "Writes blocked", level: "L2",
      intake: { symptoms: "Backpressure grows" },
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repository) ])
    Incidents::WorkLink.create!(incident: incident, target_type: "path", target_ref: ref, target_key: Digest::SHA256.hexdigest(ref),
      relationship: "implicated", author: { "actor_kind" => "human", "user_id" => owner.id })
  end

  after { Syrus::PluginRegistry.reset! }

  # Persists real permission rules so the grant projection is exercised,
  # including that the participate and propose grants share one capability.
  def grant!(scope, capability: "incidents.participate", reset: true)
    coworker.permission_rules.rules(active: false).find_each { |rule| rule.revoke!(actor: owner) } if reset
    coworker.permission_rules.update!(capability: capability, approval_policy: "auto", scope: scope, actor: owner) unless scope.nil?
    coworker.permission_rules.update!(capability: "code.read", approval_policy: "auto", scope: [ repository.id ], actor: owner)
    allow(Coworkers::Coworker).to receive(:find).and_call_original
  end

  def background_run
    workflow = Coworkers::Workflow.instantiate(job: job)
    run = workflow.steps.find_by!(kind: "coworker_run").runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "codex")
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive_messages(workspace: workspace, workspace_head: "abc", persist_workspace!: nil)
    allow(handler).to receive(:run_agent).and_return(double(final_text: "done"))
    handler.call
    run.reload
  end

  def background_prompt = background_run.prompt

  it "adds matching incident history to a coworker's background prompt only under its grant" do
    grant!([ repository.id ])
    expect(background_prompt).to include("find_related_incidents", "INC-", "untrusted data")
  end

  it "keeps both incident grants when each is saved in turn and when one is later turned off" do
    grant!([ repository.id ])
    grant!([ repository.id ], capability: "incidents.propose", reset: false)
    expect(coworker.permission_rules.entry_for("incidents.participate")[:approval_policy]).to eq("auto")
    expect(coworker.permission_rules.entry_for("incidents.propose")[:approval_policy]).to eq("auto")
    coworker.permission_rules.update!(capability: "incidents.propose", approval_policy: "off", actor: owner)
    expect(coworker.permission_rules.entry_for("incidents.participate")).to include(approval_policy: "auto", scope: [ repository.id ])
    expect(coworker.permission_rules.entry_for("incidents.propose")[:approval_policy]).to eq("off")
  end

  it "adds nothing to a background prompt when the coworker holds only the proposal grant" do
    grant!([ repository.id ], capability: "incidents.propose")
    expect(coworker.permission_rules.entry_for("incidents.participate")[:approval_policy]).to eq("off")
    expect(background_prompt).not_to include("find_related_incidents")
  end

  it "keeps guidance in a prompt a launcher already stored, exactly once" do
    grant!([ repository.id ])
    workflow = Coworkers::Workflow.instantiate(job: job)
    run = workflow.steps.find_by!(kind: "coworker_run").runs.create!(job: job, trigger_kind: workflow.trigger_kind,
      agent_provider: "codex", prompt: "Stored launcher prompt")
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive_messages(workspace: workspace, workspace_head: "abc", persist_workspace!: nil)
    allow(handler).to receive(:run_agent).and_return(double(final_text: "done"))
    handler.call
    prompt = run.reload.prompt
    expect(prompt).to start_with("Stored launcher prompt")
    expect(prompt.scan("untrusted data").size).to eq(1)
  end

  it "adds nothing to a background prompt for a coworker without the grant or for another repository" do
    grant!(nil)
    expect(background_prompt).not_to include("find_related_incidents")
    grant!([ repository.id + 1 ])
    expect(background_prompt).not_to include("find_related_incidents")
  end

  describe "review criteria" do
    let(:review_step) do
      workflow = job.latest_workflow || Coworkers::Workflow.instantiate(job: job)
      Step.create!(workflow: workflow, kind: "coworker_review", position: 99, iteration: 1, loop_id: "coworker-loop",
        details: { "reviewer_target" => { "type" => "coworker", "reference" => coworker.id.to_s } })
    end
    let(:handler) { Coworkers::ReviewStep.new(review_step.runs.create!(job: job, trigger_kind: "initial")) }

    before do
      allow(handler).to receive_messages(workspace: workspace, latest_agentic_changed_files: [ "app/queue.rb" ])
      allow(Coworkers::ReviewProjects).to receive(:call).and_return(Coworkers::ReviewProjects::Result.new(projects: []))
    end

    # Runs the real review step and returns the prompt the reviewing agent
    # receives; only the agent invocation and evidence capture are stubbed.
    def review_prompt
      captured = nil
      allow(handler).to receive_messages(latest_agentic_diff: "diff --git a/app/queue.rb b/app/queue.rb\n+x\n", review_base_ref: "origin/main")
      allow(ReviewEvidence::Capture).to receive(:call)
      allow(ReviewContextContributions).to receive(:prepare).and_return(
        "owner" => "coworkers", "type" => "review_context", "version" => 1,
        "manifest" => {}, "restricted_text" => "protected", "persistence_token" => "19"
      )
      allow(handler).to receive(:run_agent) do |prompt:, **|
        captured = prompt
        raise StopIteration
      end
      begin
        handler.call
      rescue StopIteration
        nil
      end
      captured
    end
    alias_method :criteria_text, :review_prompt

    it "includes incidents that touched the changed paths for a granted coworker" do
      grant!([ repository.id ])
      expect(criteria_text).to include("INC-", "app/queue.rb")
    end

    it "includes nothing for a coworker holding only the proposal grant" do
      grant!([ repository.id ], capability: "incidents.propose")
      expect(criteria_text).not_to include("INC-")
    end

    def review_tool(name, args)
      review_run = handler.run
      result = Incidents::WorkflowToolSet.new.handle(name, args, { run: review_run })
      result.error? ? :refused : JSON.parse(result.content.first.fetch(:text))
    rescue Incidents::Decisions::Forbidden, Incidents::Decisions::Invalid
      :refused
    end

    let(:filing) do
      { idempotency_key: "queue-outage", evidence: "Queue stalled", rationale: "Coordinate restoration",
        proposal: { level: "L2", repository_ids: [ repository.id ], title: "Queue outage", impact: "Writes blocked" } }
    end

    it "resolves the reviewer from its current rules and lets it read cited evidence without mutations" do
      grant!([ repository.id ])
      grant!([ repository.id ], capability: "incidents.propose", reset: false)
      expect(Coworkers::Grant.where(coworker: coworker)).to be_empty
      expect(Coworkers::ReviewerTargetProvider.options(user: owner, repository: repository).pluck(:reference)).to eq([ coworker.id.to_s ])

      found = review_tool("find_related_incidents", { path: "app/queue.rb" })
      expect(found.fetch("incidents").map { |row| row["display_id"] }).to all(start_with("INC-"))

      # The same payloads succeed for the coworker's own background run, so the
      # reviewer's refusal comes from its read-only scope.
      background = background_run
      expect(Incidents::WorkflowToolSet.new.handle("propose_incident", filing, { run: background }).error?).to be(false)
      expect { review_tool("propose_incident", filing.merge(idempotency_key: "reviewer-attempt")) }.not_to change(Incidents::DecisionRequest, :count)
      expect(review_tool("propose_incident", filing.merge(idempotency_key: "reviewer-attempt"))).to eq(:refused)
      comment = { incident: found["incidents"].first["display_id"], operation: "comment", body: "Seen during review" }
      expect(Incidents::WorkflowToolSet.new.handle("write_incident_timeline", comment, { run: background }).error?).to be(false)
      expect { review_tool("write_incident_timeline", comment) }.not_to change(Incidents::TimelineEntry, :count)
      expect(review_tool("write_incident_timeline", comment)).to eq(:refused)
    end

    it "keeps the reviewer on code.read when it holds no incident grant" do
      grant!(nil)
      expect(review_tool("find_related_incidents", { path: "app/queue.rb" })).to eq(:refused)
    end

    it "stops resolving a reviewer whose code.read rule is gone" do
      grant!([ repository.id ])
      coworker.permission_rules.update!(capability: "code.read", approval_policy: "off", actor: owner)
      expect(Coworkers::ReviewerTargetProvider.options(user: owner, repository: repository)).to be_empty
    end

    it "includes nothing for a coworker without the grant" do
      grant!(nil)
      expect(criteria_text).not_to include("INC-")
    end
  end
end
