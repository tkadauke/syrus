require "rails_helper"

RSpec.describe "Mcp::Tools job dependency tools", :full_chat_access do
  let!(:_bootstrap_admin) { Factories.user(admin: true) }

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  before do
    allow(User).to receive(:chat_providers).and_return(%w[claude codex])
  end

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::AddJobDependencyTool,
        Mcp::Tools::RemoveJobDependencyTool,
        Mcp::Tools::ReplaceJobDependencyTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  def error_text(response)
    response.dig(:result, :content, 0, :text)
  end

  describe "add_job_dependency" do
    it "creates a JobDependency and returns the updated dependency ids" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [ prerequisite.id ], depends_on_epic_ids: [])
      expect(job.reload.depends_on_jobs).to contain_exactly(prerequisite)

      dependency = job.dependencies.sole
      expect(dependency).to have_attributes(source: "manual", created_by_user: user)
    end

    it "records visible target outcomes without disclosing status for inaccessible prerequisites" do
      job = Factories.job_record(user: user, repository: repository)
      hidden = Factories.job_record(repository: Factories.repository, state: "closed", closure_reason: "repair_exhausted")
      job.dependencies.create!(depends_on_job: hidden, source: "manual", created_by_user: user)
      target = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "closed", closure_reason: "pr_merged")

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: target.id)
      rows = payload(response).fetch(:dependencies).index_by { |row| row.fetch(:depends_on_job_id) }

      expect(rows.fetch(target.id)).to include(
        id: job.dependencies.find_by!(depends_on_job: target).id,
        state: "closed", work_status: { state: "closed", effective_state: "merged", outcome: "merged" }
      )
      expect(rows.fetch(target.id)).not_to have_key(:closure_reason)
      expect(rows.fetch(hidden.id).slice(:state, :work_status, :closure_reason)).to be_empty
    end

    it "can create a closed-mode JobDependency for wait-until-closed cleanup gates" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id, satisfaction_mode: "closed")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [ prerequisite.id ], depends_on_epic_ids: [])
      expect(job.reload.dependencies.sole).to have_attributes(satisfaction_mode: "closed", source: "manual", created_by_user: user)
    end

    it "creates and round-trips a landed JobDependency" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id, satisfaction_mode: "landed")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response).fetch(:dependencies).sole).to include(satisfaction_mode: "landed")
      expect(job.reload.dependencies.sole).to have_attributes(satisfaction_mode: "landed", source: "manual", created_by_user: user)
    end

    it "rejects landed dependencies on Epics" do
      job = Factories.job_record(user: user, repository: repository)
      epic = Factories.epic(repository: repository)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_epic_id: epic.id, satisfaction_mode: "landed")

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to include("must be a Job")
    end

    it "can create a deployment-stage JobDependency with the required stage name" do
      stage = SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil)
      allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
      )
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool(
        "add_job_dependency",
        job_id: job.id,
        depends_on_job_id: prerequisite.id,
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response).fetch(:dependencies).sole).to include(
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
      expect(job.reload.dependencies.sole).to have_attributes(
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
    end

    it "rejects deployment-stage dependencies when the upstream repository has no deployment stages" do
      allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [], source: ".syrus.yml", note: "no deployment_stages configured")
      )
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool(
        "add_job_dependency",
        job_id: job.id,
        depends_on_job_id: prerequisite.id,
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to include("requires deployment_stages to be configured")
      expect(job.reload.dependencies).to be_empty
    end

    it "rejects deployment-stage dependencies for unknown stage names" do
      stage = SyrusYml::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil)
      allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
      )
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool(
        "add_job_dependency",
        job_id: job.id,
        depends_on_job_id: prerequisite.id,
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "production"
      )

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to include("is not configured")
      expect(job.reload.dependencies).to be_empty
    end

    it "rejects deployment-stage dependencies on Epics" do
      job = Factories.job_record(user: user, repository: repository)
      epic = Factories.epic(repository: repository)

      response = call_tool(
        "add_job_dependency",
        job_id: job.id,
        depends_on_epic_id: epic.id,
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(response.dig(:result, :isError)).to be(true)
      expect(error_text(response)).to include("must be a Job")
      expect(job.reload.dependencies).to be_empty
    end

    it "updates an existing dependency satisfaction mode when requested explicitly" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual", created_by_user: user)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id, satisfaction_mode: "closed")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(job.reload.dependencies.sole.satisfaction_mode).to eq("closed")
    end

    it "rejects unknown satisfaction modes" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id, satisfaction_mode: "anything")

      expect(response.dig(:result, :isError)).to be(true)
      expect(job.reload.dependencies).to be_empty
    end

    it "is idempotent when the dependency already exists" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      2.times do
        response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id)

        expect(response.dig(:result, :isError)).to be_falsey
        expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [ prerequisite.id ])
      end

      expect(job.reload.dependencies.count).to eq(1)
    end

    it "rejects self references" do
      job = Factories.job_record(user: user, repository: repository)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: job.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("can't be the same Job")
      expect(job.reload.dependencies).to be_empty
    end

    it "rejects dependencies that would create a cycle" do
      root = Factories.job_record(user: user, repository: repository)
      leaf = Factories.job_record(user: user, repository: repository, issue_number: 43)
      JobDependency.create!(job: leaf, depends_on_job: root, source: "manual", created_by_user: user)

      response = call_tool("add_job_dependency", job_id: root.id, depends_on_job_id: leaf.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to match(/cycle/)
      expect(root.reload.dependencies).to be_empty
    end

    it "rejects cross-user Jobs" do
      job = Factories.job_record(user: user, repository: repository)
      other_user = Factories.user
      other_job = Factories.job_record(user: other_user, repository: Factories.repository(user: other_user))

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: other_job.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("job not found")
      expect(job.reload.dependencies).to be_empty
    end

    it "creates a JobDependency pointing at an Epic" do
      job = Factories.job_record(user: user, repository: repository)
      epic = Factories.epic(repository: repository)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response).fetch(:dependencies).sole).to include(depends_on_epic_id: epic.id, state: epic.state)
      expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [], depends_on_epic_ids: [ epic.id ])

      dependency = job.reload.dependencies.sole
      expect(dependency).to have_attributes(depends_on_epic: epic, source: "manual", created_by_user: user)
    end

    it "is idempotent when the epic dependency already exists" do
      job = Factories.job_record(user: user, repository: repository)
      epic = Factories.epic(repository: repository)

      2.times do
        response = call_tool("add_job_dependency", job_id: job.id, depends_on_epic_id: epic.id)
        expect(response.dig(:result, :isError)).to be_falsey
      end

      expect(job.reload.dependencies.count).to eq(1)
    end

    it "rejects cross-user Epics" do
      job = Factories.job_record(user: user, repository: repository)
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user)
      other_epic = Factories.epic(repository: other_repo)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_epic_id: other_epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("epic not found")
      expect(job.reload.dependencies).to be_empty
    end

    it "errors when neither target param is supplied" do
      job = Factories.job_record(user: user, repository: repository)

      response = call_tool("add_job_dependency", job_id: job.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("exactly one of depends_on_job_id or depends_on_epic_id")
    end

    it "errors when both target params are supplied" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)
      epic = Factories.epic(repository: repository)

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id, depends_on_epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("exactly one of depends_on_job_id or depends_on_epic_id")
    end
  end

  describe "remove_job_dependency" do
    it "destroys an existing JobDependency" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual", created_by_user: user)

      response = call_tool("remove_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [], depends_on_epic_ids: [])
      expect(job.reload.depends_on_jobs).to be_empty
    end

    it "destroys an existing JobDependency for a repository member" do
      owner = Factories.user
      shared_repository = Factories.repository(user: owner)
      member = Factories.user(admin: false)
      shared_repository.repository_memberships.create!(user: member, role: "write")
      shared_chat = ChatSession.create!(user: member, repository: shared_repository)
      job = Factories.job_record(user: owner, repository: shared_repository)
      prerequisite = Factories.job_record(user: owner, repository: shared_repository, issue_number: 43)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual", created_by_user: owner)

      raw = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::RemoveJobDependencyTool ],
        server_context: { chat_session: shared_chat }
      ).handle_json({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "remove_job_dependency", arguments: { job_id: job.id, depends_on_job_id: prerequisite.id } }
      }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [], depends_on_epic_ids: [])
      expect(job.reload.depends_on_jobs).to be_empty
    end

    context "when the chat user is an admin" do
      let(:user) { Factories.user(admin: true) }

      it "destroys a JobDependency for Jobs the admin does not own" do
        other_user = Factories.user
        other_repository = Factories.repository(user: other_user)
        job = Factories.job_record(user: other_user, repository: other_repository)
        prerequisite = Factories.job_record(user: other_user, repository: other_repository, issue_number: 43)
        JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual", created_by_user: other_user)

        response = call_tool("remove_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id)

        expect(response.dig(:result, :isError)).to be_falsey
        expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [], depends_on_epic_ids: [])
        expect(job.reload.depends_on_jobs).to be_empty
      end
    end

    it "is idempotent when the dependency row does not exist" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)

      2.times do
        response = call_tool("remove_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id)

        expect(response.dig(:result, :isError)).to be_falsey
        expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [])
      end
    end

    it "destroys an existing epic JobDependency" do
      job = Factories.job_record(user: user, repository: repository)
      epic = Factories.epic(repository: repository)
      JobDependency.create!(job: job, depends_on_epic: epic, source: "manual", created_by_user: user)

      response = call_tool("remove_job_dependency", job_id: job.id, depends_on_epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)).to include(job_id: job.id, depends_on_job_ids: [], depends_on_epic_ids: [])
      expect(job.reload.dependencies).to be_empty
    end

    it "is idempotent when the epic dependency row does not exist" do
      job = Factories.job_record(user: user, repository: repository)
      epic = Factories.epic(repository: repository)

      2.times do
        response = call_tool("remove_job_dependency", job_id: job.id, depends_on_epic_id: epic.id)

        expect(response.dig(:result, :isError)).to be_falsey
        expect(payload(response)).to include(job_id: job.id, depends_on_epic_ids: [])
      end
    end

    it "errors when neither target param is supplied" do
      job = Factories.job_record(user: user, repository: repository)

      response = call_tool("remove_job_dependency", job_id: job.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("exactly one of depends_on_job_id or depends_on_epic_id")
    end

    it "errors when both target params are supplied" do
      job = Factories.job_record(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 43)
      epic = Factories.epic(repository: repository)

      response = call_tool("remove_job_dependency", job_id: job.id, depends_on_job_id: prerequisite.id, depends_on_epic_id: epic.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("exactly one of depends_on_job_id or depends_on_epic_id")
    end
  end

  describe "replace_job_dependency" do
    it "atomically replaces an edge and preserves its satisfaction mode" do
      job = Factories.job_record(user: user, repository: repository)
      old_dependency = Factories.job_record(user: user, repository: repository, issue_number: 43)
      new_dependency = Factories.job_record(user: user, repository: repository, issue_number: 44)
      JobDependency.create!(job:, depends_on_job: old_dependency, satisfaction_mode: "closed", source: "manual")

      response = call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: new_dependency.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response).fetch(:dependencies).sole).to include(depends_on_job_id: new_dependency.id, state: new_dependency.state)
      expect(job.reload.dependencies.sole).to have_attributes(depends_on_job: new_dependency, satisfaction_mode: "closed")
    end

    it "rolls back removal when the replacement is invalid" do
      job = Factories.job_record(user: user, repository: repository)
      old_dependency = Factories.job_record(user: user, repository: repository, issue_number: 43)
      JobDependency.create!(job:, depends_on_job: old_dependency, source: "manual")

      response = call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: job.id)

      expect(response.dig(:result, :isError)).to be true
      expect(job.reload.depends_on_jobs).to contain_exactly(old_dependency)
    end

    it "rejects a replacement that creates a multi-Job cycle and keeps the old edge" do
      job = Factories.job_record(user: user, repository: repository)
      old_dependency = Factories.job_record(user: user, repository: repository, issue_number: 43)
      middle = Factories.job_record(user: user, repository: repository, issue_number: 44)
      leaf = Factories.job_record(user: user, repository: repository, issue_number: 45)
      JobDependency.create!(job:, depends_on_job: old_dependency, source: "manual")
      JobDependency.create!(job: middle, depends_on_job: job, source: "manual")
      JobDependency.create!(job: leaf, depends_on_job: middle, source: "manual")

      response = call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: leaf.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("cycle")
      expect(job.reload.depends_on_jobs).to contain_exactly(old_dependency)
    end

    it "rejects a replacement from another repository and keeps the old edge" do
      job = Factories.job_record(user: user, repository: repository)
      old_dependency = Factories.job_record(user: user, repository: repository, issue_number: 43)
      replacement = Factories.job_record(user: user, repository: Factories.repository(user: user), issue_number: 44)
      JobDependency.create!(job:, depends_on_job: old_dependency, source: "manual")

      response = call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: replacement.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("same repository")
      expect(job.reload.depends_on_jobs).to contain_exactly(old_dependency)
    end

    it "does not run dependency wakeups until the final edge set commits" do
      job = Factories.job_record(user: user, repository: repository)
      old_dependency = Factories.job_record(user: user, repository: repository, issue_number: 43)
      new_dependency = Factories.job_record(user: user, repository: repository, issue_number: 44)
      JobDependency.create!(job:, depends_on_job: old_dependency, source: "manual")
      observed_edges = []
      allow_any_instance_of(Job).to receive(:recheck_queued_workflow_start_blocks!) do |callback_job|
        observed_edges << callback_job.dependencies.reload.pluck(:depends_on_job_id) if callback_job.id == job.id
      end

      call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: new_dependency.id)

      expect(observed_edges).not_to be_empty
      expect(observed_edges).to all(eq([ new_dependency.id ]))
      expect(job.reload.depends_on_jobs).to contain_exactly(new_dependency)
    end
  end

  describe "dependency edits on a started Job" do
    let(:admin_prerequisite) { Factories.job_record(user: user, repository: repository, issue_number: 700, state: "running") }

    def running_job_with_active_run
      job = Factories.job_record(user: user, repository: repository, issue_number: 701, state: "running")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "claude", state: "running")
      attach_work_unit(workflow, state: "running")
      run = Run.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "running")
      [ job, workflow, run ]
    end

    it "rejects adding an unsatisfied dependency while a Run is active and rolls the edit back" do
      job, workflow, run = running_job_with_active_run

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: admin_prerequisite.id)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include(run.slug)
      expect(job.reload.dependencies).to be_empty
      expect(job).to be_running
      expect(workflow.reload).to be_running
    end

    def confirm_hold(response)
      action = ChatPendingAction.find(payload(response).fetch(:pending_action_id))
      expect(action).to have_attributes(action: "hold_job", state: "pending")
      action.confirm!(user: user)
      action.reload
    end

    it "requests a confirmed hold carrying the edit with hold_running: true" do
      job, workflow, run = running_job_with_active_run

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: admin_prerequisite.id, hold_running: true, reason: "out of turn")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(job.reload.dependencies).to be_empty
      expect(run.reload).to be_running

      action = confirm_hold(response)

      expect(action).to be_confirmed
      expect(action.reason).to eq("out of turn")
      expect(job.reload.dependencies.count).to eq(1)
      expect(job.state).to eq("queued")
      expect(run.reload).to be_cancelled
      expect(workflow.reload).to be_cancelled
    end

    it "refuses hold_running for a Job the user neither owns nor administers" do
      other = Factories.user
      repository.repository_memberships.create!(user: other, role: "write")
      job, _workflow, run = running_job_with_active_run
      other_session = ChatSession.create!(user: other, repository: repository)
      other_server = MCP::Server.new(name: "syrus-chat-sidecar", tools: [ Mcp::Tools::AddJobDependencyTool ],
        server_context: { chat_session: other_session })
      grant_full_chat_access(other)

      raw = other_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call",
        params: { name: "add_job_dependency", arguments: { job_id: job.id, depends_on_job_id: admin_prerequisite.id, hold_running: true } } }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be true
      expect(error_text(response)).to include("requires owning the Job")
      expect(ChatPendingAction.where(action: "hold_job")).to be_empty
      expect(run.reload).to be_running
    end

    it "rejects a replacement by default and requests a confirmed hold with hold_running: true" do
      job, _workflow, run = running_job_with_active_run
      old_dependency = Factories.job_record(user: user, repository: repository, issue_number: 702, state: "closed", closure_reason: "pr_merged")
      JobDependency.create!(job: job, depends_on_job: old_dependency, source: "manual")

      rejected = call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: admin_prerequisite.id)
      expect(rejected.dig(:result, :isError)).to be true
      expect(error_text(rejected)).to include(run.slug)
      expect(job.reload.depends_on_jobs).to contain_exactly(old_dependency)

      held = call_tool("replace_job_dependency", job_id: job.id,
        remove_dependency_job_id: old_dependency.id, add_dependency_job_id: admin_prerequisite.id, hold_running: true)
      expect(held.dig(:result, :isError)).to be_falsey
      expect(job.reload.depends_on_jobs).to contain_exactly(old_dependency)

      expect(confirm_hold(held)).to be_confirmed
      expect(job.reload.depends_on_jobs).to contain_exactly(admin_prerequisite)
      expect(job.state).to eq("queued")
    end

    it "rejects removing a dependency while a Run is active and requests a confirmed hold with hold_running: true" do
      job, workflow, run = running_job_with_active_run
      dependency = JobDependency.create!(job: job, depends_on_job: admin_prerequisite, source: "manual")
      other = Factories.job_record(user: user, repository: repository, issue_number: 704, state: "running")
      JobDependency.create!(job: job, depends_on_job: other, source: "manual")

      rejected = call_tool("remove_job_dependency", job_id: job.id, depends_on_job_id: admin_prerequisite.id)
      expect(rejected.dig(:result, :isError)).to be true
      expect(error_text(rejected)).to include(run.slug)
      expect(JobDependency.exists?(dependency.id)).to be true
      expect(workflow.reload).to be_running

      held = call_tool("remove_job_dependency", job_id: job.id, depends_on_job_id: admin_prerequisite.id, hold_running: true)
      expect(held.dig(:result, :isError)).to be_falsey
      expect(JobDependency.exists?(dependency.id)).to be true

      expect(confirm_hold(held)).to be_confirmed
      expect(JobDependency.exists?(dependency.id)).to be false
      expect(run.reload).to be_cancelled
      expect(workflow.reload).to be_cancelled
    end

    it "returns a running Job with a blocked Workflow to the waiting state" do
      job = Factories.job_record(user: user, repository: repository, issue_number: 703, state: "running")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "claude", state: "blocked")
      attach_work_unit(workflow, state: "blocked")

      response = call_tool("add_job_dependency", job_id: job.id, depends_on_job_id: admin_prerequisite.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(job.reload.state).to eq("queued")
      expect(workflow.reload).to be_cancelled
    end
  end
end
