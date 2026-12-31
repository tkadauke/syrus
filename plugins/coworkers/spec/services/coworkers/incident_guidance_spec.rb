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
  def grant!(scope, capability: "incidents.participate")
    coworker.permission_rules.rules(active: false).find_each { |rule| rule.revoke!(actor: owner) }
    coworker.permission_rules.update!(capability: capability, approval_policy: "auto", scope: scope, actor: owner) unless scope.nil?
    coworker.permission_rules.update!(capability: "code.read", approval_policy: "auto", scope: [ repository.id ], actor: owner)
    allow(Coworkers::Coworker).to receive(:find).and_call_original
  end

  def background_prompt
    workflow = Coworkers::Workflow.instantiate(job: job)
    run = workflow.steps.find_by!(kind: "coworker_run").runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "codex")
    handler = Coworkers::RunStep.new(run)
    allow(handler).to receive_messages(workspace: workspace, workspace_head: "abc", persist_workspace!: nil)
    allow(handler).to receive(:run_agent).and_return(double(final_text: "done"))
    handler.call
    run.reload.prompt
  end

  it "adds matching incident history to a coworker's background prompt only under its grant" do
    grant!([ repository.id ])
    expect(background_prompt).to include("find_related_incidents", "INC-", "untrusted data")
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
      allow(Syrus::Host::ReviewerTargets).to receive(:resolve).and_return(record: coworker)
    end

    def criteria = handler.send(:review_criteria)

    it "includes incidents that touched the changed paths for a granted coworker" do
      grant!([ repository.id ])
      expect(criteria.join("\n")).to include("INC-", "app/queue.rb")
    end

    it "includes nothing for a coworker holding only the proposal grant" do
      grant!([ repository.id ], capability: "incidents.propose")
      expect(criteria.join("\n")).not_to include("INC-")
    end

    it "gives the review prompt the incident scope while the reviewer's tools stay on code.read" do
      grant!([ repository.id ])
      prompt_grants = Coworkers::RunContextContributor.review_prompt_grants(coworker, job)
      expect(prompt_grants[:capability_scopes].keys).to eq([ "incidents.participate" ])
      tool_context = Coworkers::RunContextContributor.reviewer_context(coworker, handler.run)
      expect(tool_context[:granted_capabilities]).to eq([ "code.read" ])
    end

    it "includes nothing for a coworker without the grant" do
      grant!(nil)
      expect(criteria.join("\n")).not_to include("INC-")
    end
  end
end
