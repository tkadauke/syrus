require "rails_helper"

RSpec.describe Mcp::Tools::InvestigationProposeJobTool do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:source_job) do
    Job.create!(
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: "Investigate flaky mutation results",
      issue_body: "Find out what is failing.",
      investigation: true
    )
  end
  let(:workflow) { Workflows::Investigation.instantiate(job: source_job) }
  let(:run) do
    step = workflow.steps.find_by!(kind: "investigate")
    step.runs.create!(job: source_job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
  end

  def call_tool(title: "Fix mutation timeout", description: "Make the mutation runner report timeouts clearly.", planned_execution: { capabilities: { os: [ "linux" ] } }, context_run: run)
    described_class.call(
      title: title,
      description: description,
      planned_execution: planned_execution,
      server_context: { run: context_run }
    )
  end

  def payload(response)
    JSON.parse(response.content.first[:text])
  end

  it "uses the workflow propose_job tool name" do
    expect(described_class.tool_name).to eq("propose_job")
  end

  it "creates a triaging follow-up Job without starting it" do
    response = call_tool

    expect(response).not_to be_error
    proposed = Job.find(payload(response).fetch("id"))
    expect(proposed).to have_attributes(
      repository: repository,
      kind: "direct",
      issue_title: "Fix mutation timeout",
      state: "triaging",
      triaging_reason: "proposed_job"
    )
    expect(proposed.issue_body).to include("Make the mutation runner report timeouts clearly.")
    expect(proposed.issue_body).to include(source_job.slug)
    expect(proposed.planned_execution_json).to include(
      "source" => "explicit",
      "capabilities" => { "os" => [ "linux" ] }
    )
    expect(proposed.workflows).to be_empty
    expect(workflow.reload.artifact("proposed_job_ids")).to eq([ proposed.id ])
  end

  it "rejects a proposal without declared capabilities" do
    response = call_tool(planned_execution: { project_label: "Backend" })

    expect(response).to be_error
    expect(response.content.first[:text]).to include("planned_execution.capabilities is required")
    expect(Job.where(issue_title: "Fix mutation timeout")).to be_empty
  end

  it "is not authorized from a non-investigation step" do
    implement_job = Factories.job
    response = call_tool(context_run: implement_job.initial_run)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("not_authorized")
    expect(Job.where(issue_title: "Fix mutation timeout")).to be_empty
  end

  it "caps proposals from one investigation workflow" do
    workflow.set_artifact!("proposed_job_ids", (1..described_class::MAX_PROPOSALS_PER_WORKFLOW).to_a)

    response = call_tool

    expect(response).to be_error
    expect(response.content.first[:text]).to include("at most #{described_class::MAX_PROPOSALS_PER_WORKFLOW}")
  end

  describe "from an implementation step" do
    let(:implement_job) { Factories.job(user: user, repository: repository) }
    let(:implement_workflow) { implement_job.workflows.first }
    let(:implement_run) do
      step = implement_workflow.steps.find_by!(kind: "implement")
      step.runs.create!(job: implement_job, trigger_kind: implement_workflow.trigger_kind, agent_provider: implement_workflow.agent_provider)
    end

    it "creates a triaging follow-up that names the work it came from" do
      response = call_tool(context_run: implement_run)

      expect(response).not_to be_error
      proposed = Job.find(payload(response).fetch("id"))
      expect(proposed).to have_attributes(state: "triaging", triaging_reason: "proposed_job")
      expect(proposed.issue_body).to include("Proposed during work on [#{implement_job.slug}](/jobs/#{implement_job.id})")
      expect(implement_workflow.reload.artifact("proposed_job_ids")).to eq([ proposed.id ])
    end

    it "returns the existing proposal when a rerun proposes the same follow-up again" do
      first = payload(call_tool(context_run: implement_run))
      rerun = implement_run.step.runs.create!(
        job: implement_job, trigger_kind: implement_workflow.trigger_kind, agent_provider: implement_workflow.agent_provider
      )

      second = payload(call_tool(title: "  fix MUTATION timeout ", context_run: rerun))

      expect(second).to include("id" => first.fetch("id"), "already_proposed" => true)
      expect(Job.where(triaging_reason: "proposed_job", repository: repository).count).to eq(1)
    end

    it "caps an implementation workflow at fewer proposals than an investigation" do
      implement_workflow.set_artifact!(
        "proposed_job_ids", (1..described_class::MAX_IMPLEMENTATION_PROPOSALS_PER_WORKFLOW).to_a
      )

      response = call_tool(context_run: implement_run)

      expect(response).to be_error
      expect(response.content.first[:text]).to include("a workflow may propose at most #{described_class::MAX_IMPLEMENTATION_PROPOSALS_PER_WORKFLOW}")
    end

    describe "dependencies on existing Jobs" do
      let(:prerequisite) { Factories.job(user: user, repository: repository) }

      def propose(**extra)
        call_tool_with(extra)
      end

      def call_tool_with(extra)
        described_class.call(
          title: "Dependent follow-up",
          description: "Do the dependent part.",
          planned_execution: { capabilities: { os: [ "linux" ] } },
          server_context: { run: implement_run },
          **extra
        )
      end

      it "records bare dependency IDs with the success satisfaction mode and reports them" do
        response = propose(depends_on_job_ids: [ prerequisite.id ])

        expect(response).not_to be_error
        result = payload(response)
        expect(result.fetch("dependencies")).to eq([
          { "job_id" => prerequisite.id, "slug" => prerequisite.slug, "satisfaction_mode" => "success" }
        ])
        dependency = Job.find(result.fetch("id")).dependencies.sole
        expect(dependency).to have_attributes(
          depends_on_job: prerequisite, satisfaction_mode: "success", source: "manual", created_by_user: user
        )
      end

      it "preserves explicit requirements" do
        response = propose(dependency_requirements: [ { job_id: prerequisite.id, satisfaction_mode: "landed" } ])

        expect(response).not_to be_error
        expect(Job.find(payload(response).fetch("id")).dependencies.sole.satisfaction_mode).to eq("landed")
      end

      it "stays blocked after acceptance until the dependency succeeds" do
        proposed = Job.find(payload(propose(depends_on_job_ids: [ prerequisite.id ])).fetch("id"))

        proposed.accept_triage!

        proposed.reload
        expect(proposed.dependencies_satisfied_for_execution?).to be(false)
        expect(proposed.state).to eq("queued")
        expect(proposed.runs.where(state: %w[running succeeded])).to be_empty

        prerequisite.update_columns(state: "closed", closure_reason: "pr_merged")
        expect(proposed.reload.dependencies_satisfied_for_execution?).to be(true)
      end

      it "allows a follow-up to depend on the Job that proposes it" do
        response = propose(depends_on_job_ids: [ implement_job.id ])

        expect(response).not_to be_error
        expect(Job.find(payload(response).fetch("id")).dependencies.sole.depends_on_job).to eq(implement_job)
      end

      it "rejects unknown, inaccessible and invalid targets without leaving a Job" do
        other_user_job = Factories.job_with_run(user: Factories.user, repository: Factories.repository(user: Factories.user))
        [
          { depends_on_job_ids: [ 0 ] },
          { depends_on_job_ids: [ other_user_job.id ] },
          { dependency_requirements: [ { job_id: prerequisite.id, satisfaction_mode: "bogus" } ] },
          { dependency_requirements: [ { job_id: prerequisite.id, satisfaction_mode: "deployment_stage" } ] }
        ].each do |input|
          expect(propose(**input)).to be_error, input.inspect
        end

        expect(Job.where(issue_title: "Dependent follow-up")).to be_empty
        expect(implement_workflow.reload.artifact("proposed_job_ids")).to be_blank
      end

      it "rolls back the proposal when a dependency edge is rejected" do
        allow(JobDependency).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(JobDependency.new))

        expect(propose(depends_on_job_ids: [ prerequisite.id ])).to be_error
        expect(Job.where(issue_title: "Dependent follow-up")).to be_empty
        expect(implement_workflow.reload.artifact("proposed_job_ids")).to be_blank
      end

      it "returns the existing proposal and its dependencies on a duplicate without new edges" do
        first = payload(propose(depends_on_job_ids: [ prerequisite.id ]))
        second = payload(propose(depends_on_job_ids: [ prerequisite.id ]))

        expect(second).to include("id" => first.fetch("id"), "already_proposed" => true)
        expect(second.fetch("dependencies")).to eq(first.fetch("dependencies"))
        expect(JobDependency.where(job_id: first.fetch("id")).count).to eq(1)
      end
    end
  end
end
