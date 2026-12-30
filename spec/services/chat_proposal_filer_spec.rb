require "rails_helper"

RSpec.describe ChatProposalFiler do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:session) { ChatSession.create!(repository: repository, user: user) }

  def proposal(slug:, title:, kind: "syrus_issue", body: "Body for #{title}", labels: nil, **attrs)
    ChatProposal.create!({
      chat_session: session,
      slug: slug,
      title: title,
      body: body,
      kind: kind,
      labels: labels
    }.merge(attrs))
  end

  def depends_on(proposal, dependency)
    ChatProposalDependency.create!(proposal: proposal, depends_on: dependency)
  end

  def stub_deployment_stage(name = "staging")
    stage = SyrusYml::DeploymentStage.new(name: name, label: name.titleize, tag: name, tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
  end

  def count_selects(&block)
    count = 0
    record = lambda do |*args|
      payload = args.last
      count += 1 if payload[:name] != "SCHEMA" && payload[:sql].match?(/\ASELECT/i)
    end
    ActiveSupport::Notifications.subscribed(record, "sql.active_record", &block)
    count
  end

  describe "#file!" do
    it "copies a User proposer to a direct Job and preserves it after the proposal is discarded" do
      proposer = Factories.user(email_address: "job-proposer@example.com")
      job_proposal = proposal(slug: "proposed-job", title: "Proposed Job", proposer: proposer)

      described_class.new(user: user, repository: repository).file!([ job_proposal ])
      job = job_proposal.reload.job
      job_proposal.destroy!

      expect(job.reload).to have_attributes(
        proposer: proposer,
        proposer_type: "User",
        proposer_id: proposer.id
      )
    end

    it "materializes a direct Job with no proposer when the proposal has none" do
      job_proposal = proposal(slug: "syrus-proposed-job", title: "Syrus-proposed Job")

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.not_to raise_error

      expect(job_proposal.reload.job.proposer).to be_nil
    end

    it "uses an urgent proposal priority for the Job and its first enqueue" do
      urgent = proposal(slug: "urgent", title: "Urgent", priority: "urgent")
      prior_enqueue_count = ActiveJob::Base.queue_adapter.enqueued_jobs.length

      described_class.new(user: user, repository: repository).file!([ urgent ])

      expect(urgent.reload.job).to have_attributes(priority: "urgent")
      run = urgent.job.runs.first!
      new_enqueues = ActiveJob::Base.queue_adapter.enqueued_jobs.drop(prior_enqueue_count)
      run_enqueue = new_enqueues.find do |entry|
        entry[:job] == RunJob && entry[:args] == [ run.id ]
      end
      expect(run_enqueue.fetch(:priority)).to eq(Job::PRIORITY_TO_SQ.fetch("urgent"))
    end

    it "files a leaf after its upstream closure and wires Job dependencies" do
      root = proposal(slug: "a", title: "Root")
      middle = proposal(slug: "b", title: "Middle")
      leaf = proposal(slug: "c", title: "Leaf")
      depends_on(middle, root)
      depends_on(leaf, middle)

      expect {
        described_class.new(user: user, repository: repository).file!([ leaf ])
      }.to change(Job, :count).by(3)
        .and change(JobDependency, :count).by(2)
        .and have_enqueued_job(RunJob).exactly(:once)

      expect([ root, middle, leaf ].map { |p| p.reload.state }).to all(eq("confirmed"))
      expect([ root, middle, leaf ].map(&:job)).to all(be_present)
      expect(middle.job.dependencies.first.depends_on_job).to eq(root.job)
      expect(leaf.job.dependencies.first.depends_on_job).to eq(middle.job)
    end

    it "wires Job proposal dependencies on existing Epics" do
      prerequisite = Factories.epic(user: user, repository: repository)
      job_proposal = proposal(
        slug: "job-after-epic",
        title: "Job after Epic",
        depends_on_epic_ids: [ prerequisite.id ]
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.to change(JobDependency, :count).by(1)

      dependency = job_proposal.reload.job.dependencies.first
      expect(dependency).to have_attributes(
        depends_on_epic_id: prerequisite.id,
        depends_on_job_id: nil,
        source: "manual",
        created_by_user: user
      )
    end

    it "copies goal provenance from a direct Job proposal to the created Job" do
      goal = ChatGoal.create!(
        chat_session: session,
        user: user,
        repository: repository,
        prompt: "Generate work from this goal"
      )
      job_proposal = proposal(slug: "goal-job", title: "Goal Job")
      job_proposal.update!(
        chat_goal: goal,
        goal_prompt_snapshot: ChatProposal.goal_prompt_snapshot_for(goal)
      )

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expect(job_proposal.reload.chat_goal).to eq(goal)
      expect(job_proposal.job).to have_attributes(
        chat_goal_id: goal.id,
        goal_prompt_snapshot: include("prompt" => "Generate work from this goal")
      )
    end

    it "refuses to file direct Job proposals for read-tier collaborators" do
      repository
      collaborator = Factories.user(email_address: "filer-reader@example.com", admin: false)
      repository.repository_memberships.create!(user: collaborator, role: "read")
      collaborator_session = ChatSession.create!(repository: repository, user: collaborator)
      job_proposal = ChatProposal.create!(
        chat_session: collaborator_session,
        repository: repository,
        slug: "read-only-job",
        title: "Read-only Job",
        body: "This should not be filed.",
        kind: "job"
      )
      job_count = Job.count

      expect {
        described_class.new(user: collaborator, repository: repository).file!([ job_proposal ])
      }.to raise_error(ArgumentError, /write access/)
      expect(Job.count).to eq(job_count)
    end

    it "wires Job proposal dependencies on existing Jobs" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
      job_proposal = proposal(
        slug: "job-after-job",
        title: "Job after Job",
        depends_on_job_ids: [ prerequisite.id ]
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.to change(JobDependency, :count).by(1)

      dependency = job_proposal.reload.job.dependencies.first
      expect(dependency).to have_attributes(
        depends_on_job_id: prerequisite.id,
        depends_on_epic_id: nil,
        source: "manual",
        created_by_user: user
      )
    end

    it "creates backlog-routed direct Jobs without advancing or starting an initial workflow" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
      prerequisite.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)
      job_proposal = proposal(
        slug: "backlog-direct",
        title: "Backlog direct",
        route_to_backlog: true,
        depends_on_job_ids: [ prerequisite.id ]
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.to change(Job, :count).by(1)
        .and change(JobDependency, :count).by(1)
        .and have_enqueued_job(RunJob).exactly(0).times

      job = job_proposal.reload.job
      expect(job).to be_backlog
      expect(job.owner_user).to eq(user)
      expect(job.dependencies.first.depends_on_job).to eq(prerequisite)
      expect(job.workflows).to be_empty
      expect(job.runs).to be_empty
    end

    it "creates a backlog-routed standalone Epic in backlog while retaining ready as the default" do
      backlog_proposal = proposal(slug: "backlog-epic", title: "Backlog Epic", kind: "epic", route_to_backlog: true)
      ready_proposal = proposal(slug: "ready-epic", title: "Ready Epic", kind: "epic")

      described_class.new(user: user, repository: repository).file!([ backlog_proposal, ready_proposal ])

      expect(backlog_proposal.reload.epic).to be_backlog
      expect(ready_proposal.reload.epic).to be_ready
    end

    it "creates an investigation-flagged direct Job that dispatches Workflows::Investigation" do
      job_proposal = proposal(
        slug: "investigate-flaky-deploys",
        title: "Investigate flaky deploys",
        body: "Look into why deploys keep failing and report back.",
        investigation: true
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.to change(Job, :count).by(1)
        .and have_enqueued_job(RunJob).exactly(:once)

      job = job_proposal.reload.job
      expect(job.kind).to eq("direct")
      expect(job.investigation?).to eq(true)
      expect(job.issue_body).to eq("Look into why deploys keep failing and report back.")

      workflow = job.workflows.last
      expect(workflow.trigger_kind).to eq("investigation")
    end

    it "rejects investigation intent when the proposal targets an Epic" do
      epic = Factories.epic(user: user, repository: repository)
      job_proposal = session.proposals.build(
        slug: "investigate-under-epic",
        title: "Investigate under epic",
        body: "Look into it.",
        kind: "job",
        investigation: true,
        target_epic: epic,
        repository: repository
      )

      expect(job_proposal).not_to be_valid
      expect(job_proposal.errors[:base]).to include(Job::INVESTIGATION_EPIC_ERROR)
    end

    it "does not flag a Job investigation when the proposal omits it" do
      job_proposal = proposal(slug: "normal-job", title: "Normal job")

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expect(job_proposal.reload.job.investigation?).to eq(false)
    end

    it "applies a provider override from the proposal onto the filed Job" do
      job_proposal = proposal(slug: "pinned-job", title: "Pinned job", provider_setting: "codex")

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      job = job_proposal.reload.job
      expect(job.job_provider_setting).to eq("codex")
      expect(job.agent_provider).to eq("codex")
    end

    it "keeps repository-default provider resolution for proposals without an override" do
      job_proposal = proposal(slug: "default-provider-job", title: "Default provider job")

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      job = job_proposal.reload.job
      expect(job.job_provider_setting).to eq("default")
      expect(job.agent_provider).to eq(user.agent_provider)
    end

    it "preserves explicit planned execution on the filed Job and initial Workflow" do
      job_proposal = proposal(
        slug: "ios-simulator-job",
        title: "iOS simulator job",
        planned_execution_project_label: "iOS App",
        planned_execution_target_label: "//ios:app",
        planned_execution_capabilities: { os: [ "macos" ] },
        planned_execution_source: "explicit"
      )

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expected = {
        "project_label" => "iOS App",
        "target_label" => "//ios:app",
        "capabilities" => { "os" => [ "macos" ] },
        "source" => "explicit"
      }
      job = job_proposal.reload.job
      expect(job.planned_execution_json).to eq(expected)
      expect(job.workflows.sole.planned_execution_json).to eq(expected)
    end

    it "keeps Linux as the default when a Job proposal omits planned execution" do
      job_proposal = proposal(slug: "default-placement-job", title: "Default placement job")

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expected = {
        "project_label" => nil,
        "target_label" => nil,
        "capabilities" => { "os" => [ "linux" ] },
        "source" => "defaulted"
      }
      job = job_proposal.reload.job
      expect(job.planned_execution_json).to eq(expected)
      expect(job.workflows.sole.planned_execution_json).to eq(expected)
    end

    it "resolves pending proposal-backed dependencies after the referenced proposal files" do
      upstream = proposal(slug: "upstream-job", title: "Upstream job")
      dependent = Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil)
      dependency = JobDependency.create!(
        job: dependent,
        unresolved_chat_proposal: upstream,
        source: "manual",
        created_by_user: user
      )

      described_class.new(user: user, repository: repository).file!([ upstream ])

      expect(dependency.reload).to be_resolved
      expect(dependency.depends_on_job).to eq(upstream.reload.job)
      expect(dependency.unresolved_chat_proposal).to be_nil
    end

    it "rejects Job proposal dependencies on closed unsuccessful Jobs" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
      prerequisite.update_columns(state: "closed", closure_reason: "cancelled", finished_at: Time.current)
      job_proposal = proposal(
        slug: "job-after-cancelled",
        title: "Job after Cancelled",
        depends_on_job_ids: [ prerequisite.id ]
      )

      expect {
        expect {
          described_class.new(user: user, repository: repository).file!([ job_proposal ])
        }.to raise_error(
          ArgumentError,
          "Cannot depend on #{prerequisite.slug} because it is closed as cancelled and will not satisfy dependencies."
        )
      }.to change(JobDependency, :count).by(0).and change(Job, :count).by(0)
      expect(job_proposal.reload).to be_proposed
    end

    it "allows Job proposal dependencies on successfully closed Jobs without blocking startup" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
      prerequisite.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)
      job_proposal = proposal(
        slug: "job-after-merged",
        title: "Job after Merged",
        depends_on_job_ids: [ prerequisite.id ]
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.to change(JobDependency, :count).by(1)
        .and have_enqueued_job(RunJob).exactly(:once)

      dependency = job_proposal.reload.job.dependencies.first
      expect(dependency.depends_on_job).to eq(prerequisite)
      expect(job_proposal.job.reload).to be_queued
    end

    it "keeps cascade query counts constant as one upstream frontier widens" do
      leaf = proposal(slug: "leaf", title: "Leaf")
      other = Factories.repository(user: user, owner: "acme", name: "external")
      query_count = lambda do |width|
        count_selects do
          expect(described_class.ordered_closure([ leaf ]).size).to eq(width + 1)
        end
      end

      depends_on(leaf, proposal(slug: "root", title: "Root"))
      depends_on(leaf, proposal(slug: "external", title: "External", repository: other))
      baseline = query_count.call(1)
      3.times do |index|
        depends_on(leaf, proposal(slug: "root-#{index}", title: "Root #{index}"))
        depends_on(leaf, proposal(slug: "external-#{index}", title: "External #{index}", repository: other))
      end
      expect(query_count.call(4)).to be <= baseline
    end

    it "refreshes stages once for pending gates and reads changes on each filing retry" do
      upstream = proposal(slug: "release", title: "Release")
      configure = lambda do |name|
        stub_repository_content(repository, files: {
          ".syrus.yml" => "deployment_stages:\n  - name: #{name}\n    label: Release\n    tag: #{name}\n"
        })
      end
      configure.call("production")
      RepoDeploymentStagesReader.clear_cache!(repository)
      gates = 3.times.map do |index|
        job = Factories.job_record(user: user, repository: repository, issue_number: index + 1)
        JobDependency.create!(job: job, source: "manual", unresolved_chat_proposal: upstream,
          satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production")
      end
      allow(RepoDeploymentStagesReader).to receive(:new).and_call_original
      filer = described_class.new(user: user, repository: repository)
      configure.call("staging")
      expect { filer.file!([ upstream ]) }.to raise_error(ArgumentError, /production.*not configured/)
      expect(gates.map(&:reload)).to all(be_pending)
      expect(RepoDeploymentStagesReader.for_repository(repository).stages.map(&:name)).to eq([ "staging" ])
      configure.call("production")
      filer.file!([ upstream.reload ])
      expect(gates.map { |gate| gate.reload.depends_on_job }).to all(eq(upstream.reload.job))
      expect(RepoDeploymentStagesReader).to have_received(:new).with(repository: repository, user: user).twice
    ensure
      RepoDeploymentStagesReader.clear_cache!(repository)
    end

    it "batches authorization for mixed confirmed and pending proposal slugs" do
      cards = 4.times.map do |index|
        card = proposal(slug: "upstream-#{index}", title: "Upstream #{index}")
        if index.even?
          target = Factories.job_record(user: user, repository: repository, issue_number: index + 1)
          card.update!(state: "confirmed", job: target)
        end
        card
      end
      query_count = lambda do |group|
        requirements = ProposalJobDependencyRequirements.normalize([], depends_on_slugs: group.map(&:slug))
        count_selects do
          ProposalJobDependencyRequirements.validate!(user: user, chat_session: session, requirements: requirements)
        end
      end

      pair_count = query_count.call(cards.first(2))
      expect(pair_count).to be_positive
      expect(query_count.call(cards)).to be <= pair_count
    end

    it "checks upstream visibility once for multiple pending gates owned by one user" do
      upstream = proposal(slug: "release", title: "Release")
      gates = 3.times.map do |index|
        job = Factories.job_record(user: user, repository: repository, issue_number: index + 1)
        JobDependency.create!(job: job, source: "manual", unresolved_chat_proposal: upstream)
      end
      checks = []
      record = lambda do |*args|
        payload = args.last
        checks << payload[:sql] if payload[:name] == "Job Exists?" && payload[:sql].include?("repository_memberships")
      end
      # Post-commit chat broadcasts independently authorize their recipients.
      # Measure only the pending gate resolution inside the filing transaction.
      filer = described_class.new(user: user, repository: repository)
      allow(filer).to receive(:resolve_pending_proposal_dependencies_for).and_wrap_original do |resolve, *args|
        ActiveSupport::Notifications.subscribed(record, "sql.active_record") { resolve.call(*args) }
      end
      filer.file!([ upstream ])

      expect(checks.size).to eq(1)
      expect(gates.map { |gate| gate.reload.depends_on_job }).to all(eq(upstream.reload.job))
    end

    it "retains the production gate across repositories, invalidation, retry and repeated confirmation" do
      stub_deployment_stage("production")
      other = Factories.repository(user: user, owner: "acme", name: "consumer")
      upstream = proposal(slug: "release", title: "Release")
      downstream = proposal(slug: "consume", title: "Consume", repository: other, dependency_requirements: [
        { proposal_slug: upstream.slug, satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production" }
      ])
      depends_on(downstream, upstream)
      described_class.new(user: user, repository: other).file!([ downstream ])
      gate = downstream.reload.job.dependencies.sole
      expect(gate).to have_attributes(unresolved_chat_proposal: upstream, required_deployment_stage_name: "production")
      expect(gate).not_to be_execution_dependency_satisfied
      expect(downstream.job.runs).to be_empty

      filer = described_class.new(user: user, repository: repository)
      stub_deployment_stage("staging")
      expect { filer.file!([ upstream ]) }.to raise_error(ArgumentError, /production.*widgets.*not configured/)
      expect(upstream.reload).to be_proposed
      expect(gate.reload).to be_pending
      expect(downstream.job.reload.runs).to be_empty

      stub_deployment_stage("production")
      filer.file!([ upstream ])
      expect { filer.file!([ upstream ]) }.not_to change(JobDependency, :count)
      expect(gate.reload).to have_attributes(depends_on_job: upstream.reload.job, satisfaction_mode: "deployment_stage")
      upstream.job.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)
      JobDeploymentStageStatus.create!(job: upstream.job, stage_name: "staging", reached_at: Time.current)
      expect(gate.reload).not_to be_execution_dependency_satisfied
      JobDeploymentStageStatus.create!(job: upstream.job, stage_name: "production", reached_at: Time.current)
      expect(gate.reload).to be_execution_dependency_satisfied
      expect(downstream.job.reload.runs.count).to eq(1)
    end

    it "cascades mixed gates and accepts a landed upstream still waiting for production" do
      stub_deployment_stage("production")
      filer = described_class.new(user: user, repository: repository)
      upstream = proposal(slug: "release", title: "Release")
      filer.file!([ upstream ])
      upstream.reload.job.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "a" * 40)
      middle = proposal(slug: "consumer", title: "Consumer", dependency_requirements: [
        { proposal_slug: upstream.slug, satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production" }
      ])
      leaf = proposal(slug: "leaf", title: "Leaf", dependency_requirements: [
        { proposal_slug: middle.slug, satisfaction_mode: "landed" }
      ])
      depends_on(middle, upstream)
      depends_on(leaf, middle)
      filer.file!([ leaf ])
      expect(middle.reload.job.dependencies.sole).to have_attributes(depends_on_job: upstream.job, satisfaction_mode: "deployment_stage")
      expect(leaf.reload.job.dependencies.sole).to have_attributes(depends_on_job: middle.job, satisfaction_mode: "landed")
      expect(leaf.job.runs).to be_empty
      expect(middle.job.runs).to be_empty
    end

    it "waits for a separate Epic confirmation without filing its child outside the bundle" do
      bundle = proposal(slug: "api", title: "API", kind: "epic")
      child = proposal(slug: "release-api", title: "Release API", parent_proposal: bundle)
      downstream = proposal(slug: "client", title: "Client", dependency_requirements: [
        { proposal_slug: child.slug, satisfaction_mode: "landed" }
      ])
      depends_on(downstream, child)
      described_class.new(user: user, repository: repository).file!([ downstream ])
      gate = downstream.reload.job.dependencies.sole
      expect(child.reload).to be_proposed
      expect(gate).to be_pending
      expect(downstream.job.reload).not_to be_stack_ready_for_execution

      ChatEpicProposalMaterializer.new(user: user).file!(bundle)
      expect(gate.reload).to have_attributes(depends_on_job: child.reload.job, satisfaction_mode: "landed")
      expect(child.job.epic).to eq(bundle.reload.epic)
      expect(downstream.job.reload.runs).to be_empty
    end

    it "materializes deployment-stage requirements for direct Job proposals" do
      stub_deployment_stage("staging")
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 8)
      job_proposal = proposal(
        slug: "deploy-gated-job",
        title: "Deploy gated job",
        depends_on_job_ids: [ prerequisite.id ],
        dependency_requirements: [
          {
            "job_id" => prerequisite.id,
            "satisfaction_mode" => "deployment_stage",
            "required_deployment_stage_name" => "staging"
          }
        ]
      )

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expect(job_proposal.reload.job.dependencies.sole).to have_attributes(
        depends_on_job: prerequisite,
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
    end

    it "materializes landed requirements for direct Job proposals" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 8)
      job_proposal = proposal(
        slug: "landing-gated-job",
        title: "Landing gated job",
        depends_on_job_ids: [ prerequisite.id ],
        dependency_requirements: [
          {
            "job_id" => prerequisite.id,
            "satisfaction_mode" => "landed"
          }
        ]
      )

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expect(job_proposal.reload.job.dependencies.sole).to have_attributes(
        depends_on_job: prerequisite,
        satisfaction_mode: "landed"
      )
    end

    it "rolls back invalid deployment-stage requirements before confirming direct Job proposals" do
      allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
        RepoDeploymentStagesReader::Result.new(stages: [], source: ".syrus.yml", note: "no deployment_stages configured")
      )
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 8)
      job_proposal = proposal(
        slug: "invalid-deploy-gated-job",
        title: "Invalid deploy gated job",
        depends_on_job_ids: [ prerequisite.id ],
        dependency_requirements: [
          {
            "job_id" => prerequisite.id,
            "satisfaction_mode" => "deployment_stage",
            "required_deployment_stage_name" => "staging"
          }
        ]
      )

      expect {
        expect {
          described_class.new(user: user, repository: repository).file!([ job_proposal ])
        }.to raise_error(ArgumentError, /requires deployment_stages to be configured/)
      }.to change(JobDependency, :count).by(0).and change(Job, :count).by(0)
      expect(job_proposal.reload).to be_proposed
    end

    it "attaches created Jobs to the originating chat session" do
      job_proposal = proposal(slug: "job-attachment", title: "Attached job")

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expect(session.reload.attached_jobs).to contain_exactly(job_proposal.reload.job)
    end

    it "does not duplicate Job attachments when filing is retried after confirmation" do
      job_proposal = proposal(slug: "job-retry", title: "Retry job")
      filer = described_class.new(user: user, repository: repository)

      filer.file!([ job_proposal ])

      expect {
        filer.file!([ job_proposal.reload ])
      }.not_to change { session.reload.job_attachments.count }
    end

    it "does not create a duplicate Job when confirmation uses a stale proposed record" do
      job_proposal = proposal(slug: "stale-job-retry", title: "Stale retry job")
      stale_copy = ChatProposal.find(job_proposal.id)
      filer = described_class.new(user: user, repository: repository)

      filer.file!([ job_proposal ])

      expect(stale_copy).to be_proposed
      allow(described_class).to receive(:ordered_closure).with([ stale_copy ]).and_return([ stale_copy ])
      expect {
        filer.file!([ stale_copy ])
      }.not_to change(Job, :count)
      expect(job_proposal.reload.job).to be_present
    end

    it "dedupes shared upstream proposals for bulk filing" do
      root = proposal(slug: "root", title: "Root")
      left = proposal(slug: "left", title: "Left")
      right = proposal(slug: "right", title: "Right")
      depends_on(left, root)
      depends_on(right, root)

      result = nil
      expect {
        expect {
          result = described_class.new(user: user, repository: repository).file!([ left, right ])
        }.to change(JobDependency, :count).by(2)
      }.to change(Job, :count).by(3)

      expect(result.jobs.map(&:issue_title)).to eq([ "Root", "Left", "Right" ])
      expect(left.reload.job.dependencies.first.depends_on_job).to eq(root.reload.job)
      expect(right.reload.job.dependencies.first.depends_on_job).to eq(root.job)
    end

    it "rejects proposal slug dependencies that resolve to closed unsuccessful Jobs" do
      upstream = proposal(slug: "upstream", title: "Upstream")
      described_class.new(user: user, repository: repository).file!([ upstream ])
      upstream.reload.job.update_columns(state: "closed", closure_reason: "cancelled", finished_at: Time.current)
      dependent = proposal(slug: "dependent", title: "Dependent")
      depends_on(dependent, upstream)

      expect {
        expect {
          described_class.new(user: user, repository: repository).file!([ dependent ])
        }.to raise_error(
          ArgumentError,
          "Cannot depend on #{upstream.job.slug} because it is closed as cancelled and will not satisfy dependencies."
        )
      }.to change(JobDependency, :count).by(0).and change(Job, :count).by(0)
      expect(dependent.reload).to be_proposed
    end

    it "warns for mixed Syrus and GitHub proposals and only wires Syrus Job dependencies" do
      github = proposal(slug: "gh", title: "GitHub issue", kind: "github_issue", labels: %(["bug"]))
      syrus = proposal(slug: "syrus", title: "Syrus issue")
      depends_on(syrus, github)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
      allow(client).to receive(:issues_with_label)
        .with("acme/widgets", "syrus", state: "all")
        .and_return([])
      expect(client).to receive(:create_issue)
        .with("acme/widgets", title: "GitHub issue", body: "Body for GitHub issue", labels: %w[bug syrus])
        .and_return(Struct.new(:number).new(123))

      result = described_class.new(user: user, repository: repository).file!([ syrus ])

      expect(result.warnings.join).to include("Dependencies are wired only between Syrus job proposals")
      expect(github.reload).to be_filed
      expect(github.github_issue_number).to eq(123)
      expect(github.job).to be_nil
      expect(syrus.reload.job).to be_present
      expect(JobDependency.count).to eq(0)
    end

    it "retries a confirmed GitHub issue proposal when the post-commit filing call failed" do
      github = proposal(slug: "gh-retry", title: "GitHub retry", kind: "github_issue")
      syrus = proposal(slug: "syrus-after-retry", title: "Syrus after retry")
      depends_on(syrus, github)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
      allow(client).to receive(:issues_with_label)
        .with("acme/widgets", "syrus", state: "all")
        .and_return([])
      allow(client).to receive(:create_issue)
        .with("acme/widgets", title: "GitHub retry", body: "Body for GitHub retry", labels: %w[syrus])
        .and_raise(RuntimeError, "GitHub timeout")

      expect {
        described_class.new(user: user, repository: repository).file!([ syrus ])
      }.to raise_error(RuntimeError, "GitHub timeout")

      expect(github.reload).to be_confirmed
      expect(github.github_issue_number).to be_nil
      expect(syrus.reload).to be_confirmed
      expect(syrus.job).to be_present

      allow(client).to receive(:create_issue)
        .with("acme/widgets", title: "GitHub retry", body: "Body for GitHub retry", labels: %w[syrus])
        .and_return(Struct.new(:number).new(456))

      result = described_class.new(user: user, repository: repository).file!([ syrus.reload ])

      expect(github.reload.github_issue_number).to eq(456)
      expect(result.github_issue_numbers[github.id]).to eq(456)
      expect(Job.where(issue_title: "Syrus after retry").count).to eq(1)
    end

    it "records an already-created matching GitHub issue instead of creating a duplicate on retry" do
      github = proposal(slug: "gh-existing", title: "GitHub existing", kind: "github_issue", labels: %(["bug"]))
      github.update!(state: "confirmed", filed_at: Time.current, confirmed_at: Time.current)
      existing_issue = Struct.new(:number, :title, :body, :labels, :pull_request).new(
        789,
        "GitHub existing",
        "Body for GitHub existing",
        [ Struct.new(:name).new("bug"), Struct.new(:name).new("syrus") ],
        nil
      )
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
      allow(client).to receive(:issues_with_label)
        .with("acme/widgets", "syrus", state: "all")
        .and_return([ existing_issue ])
      expect(client).not_to receive(:create_issue)

      result = described_class.new(user: user, repository: repository).file!([ github ])

      expect(github.reload.github_issue_number).to eq(789)
      expect(result.github_issue_numbers[github.id]).to eq(789)
    end

    it "does not create GitHub issues when a later database validation rolls back the confirmation" do
      github = proposal(slug: "gh-rollback", title: "GitHub rollback", kind: "github_issue")
      cancelled = Factories.job_record(user: user, repository: repository, issue_number: 7)
      cancelled.update_columns(state: "closed", closure_reason: "cancelled", finished_at: Time.current)
      syrus = proposal(
        slug: "syrus-invalid",
        title: "Invalid Syrus issue",
        depends_on_job_ids: [ cancelled.id ]
      )
      depends_on(syrus, github)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
      expect(client).not_to receive(:create_issue)

      expect {
        described_class.new(user: user, repository: repository).file!([ syrus ])
      }.to raise_error(ArgumentError, /will not satisfy dependencies/)

      expect(github.reload).to be_proposed
      expect(github.github_issue_number).to be_nil
      expect(syrus.reload).to be_proposed
    end

    it "files Epic proposals and wires Epic dependencies" do
      root = proposal(slug: "root-epic", title: "Root Epic", kind: "epic")
      leaf = proposal(slug: "leaf-epic", title: "Leaf Epic", kind: "epic")
      depends_on(leaf, root)

      result = described_class.new(user: user, repository: repository).file!([ leaf ])

      expect(result.epics.map(&:title)).to eq([ "Root Epic", "Leaf Epic" ])
      expect(root.reload).to be_confirmed
      expect(leaf.reload).to be_confirmed
      expect(root.epic).to have_attributes(title: "Root Epic", description: "Body for Root Epic")
      expect(leaf.epic.depends_on_epics).to contain_exactly(root.epic)
    end

    it "copies goal provenance from an Epic proposal to the created Epic" do
      goal = ChatGoal.create!(
        chat_session: session,
        user: user,
        repository: repository,
        prompt: "Bundle work from this goal"
      )
      epic_proposal = proposal(slug: "goal-epic", title: "Goal Epic", kind: "epic")
      epic_proposal.update!(
        chat_goal: goal,
        goal_prompt_snapshot: ChatProposal.goal_prompt_snapshot_for(goal)
      )

      result = described_class.new(user: user, repository: repository).file!([ epic_proposal ])

      expect(result.epics.sole).to have_attributes(
        chat_goal_id: goal.id,
        goal_prompt_snapshot: include("prompt" => "Bundle work from this goal")
      )
    end

    it "wires Epic proposal slug dependencies when the dependent is confirmed first" do
      upstream = proposal(slug: "upstream-epic", title: "Upstream Epic", kind: "epic")
      dependent = proposal(
        slug: "dependent-epic",
        title: "Dependent Epic",
        kind: "epic",
        epic_depends_on_tokens: JSON.generate([ upstream.slug ])
      )
      filer = described_class.new(user: user, repository: repository)

      dependent_result = filer.file!([ dependent ])
      upstream_result = filer.file!([ upstream ])

      dependent_epic = dependent_result.epics.first
      upstream_epic = upstream_result.epics.first
      expect(dependent.reload.epic_depends_on_tokens).to eq(JSON.generate([ "epic:#{upstream_epic.id}" ]))
      expect(dependent_epic.reload.depends_on_epics).to contain_exactly(upstream_epic)
    end

    it "wires Epic proposal slug dependencies when the upstream is already confirmed" do
      upstream = proposal(slug: "upstream-epic", title: "Upstream Epic", kind: "epic")
      dependent = proposal(
        slug: "dependent-epic",
        title: "Dependent Epic",
        kind: "epic",
        epic_depends_on_tokens: JSON.generate([ upstream.slug ])
      )
      filer = described_class.new(user: user, repository: repository)

      upstream_result = filer.file!([ upstream ])
      dependent_result = filer.file!([ dependent ])

      expect(dependent.reload.epic_depends_on_tokens).to eq(JSON.generate([ "epic:#{upstream_result.epics.first.id}" ]))
      expect(dependent_result.epics.first.reload.depends_on_epics).to contain_exactly(upstream_result.epics.first)
    end

    it "rejects Epic proposal slug dependencies that resolve to archived Epics" do
      upstream = proposal(slug: "upstream-epic", title: "Upstream Epic", kind: "epic")
      dependent = proposal(
        slug: "dependent-epic",
        title: "Dependent Epic",
        kind: "epic",
        epic_depends_on_tokens: JSON.generate([ upstream.slug ])
      )
      filer = described_class.new(user: user, repository: repository)
      upstream_result = filer.file!([ upstream ])
      upstream_result.epics.first.update_columns(state: "archived", archived_at: Time.current)

      expect {
        expect {
          filer.file!([ dependent ])
        }.to raise_error(
          ArgumentError,
          "Cannot depend on #{upstream_result.epics.first.slug} because it is archived and will not satisfy dependencies."
        )
      }.to change(EpicDependency, :count).by(0).and change(Epic, :count).by(0)
      expect(dependent.reload).to be_proposed
    end

    it "attaches created Epics to the originating chat session" do
      epic_proposal = proposal(slug: "epic-attachment", title: "Attached Epic", kind: "epic")

      described_class.new(user: user, repository: repository).file!([ epic_proposal ])

      expect(session.reload.attached_epics).to contain_exactly(epic_proposal.reload.epic)
    end

    it "wires Epic proposal dependencies on existing Jobs" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
      epic_proposal = proposal(
        slug: "epic-after-job",
        title: "Epic after Job",
        kind: "epic",
        depends_on_job_ids: [ prerequisite.id ]
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ epic_proposal ])
      }.to change(EpicDependency, :count).by(1)

      dependency = epic_proposal.reload.epic.dependencies.first
      expect(dependency).to have_attributes(
        depends_on_job_id: prerequisite.id,
        depends_on_epic_id: nil,
        derived: false
      )
    end

    it "rolls back proposal and Job changes when filing fails" do
      root = proposal(slug: "root", title: "Root")
      leaf = proposal(slug: "leaf", title: "Leaf")
      depends_on(leaf, root)
      filer = described_class.new(user: user, repository: repository)
      calls = 0
      allow(filer).to receive(:create_direct_job).and_wrap_original do |original, prop|
        calls += 1
        raise ActiveRecord::RecordInvalid.new(Job.new) if calls == 2

        original.call(prop)
      end

      expect {
        expect { filer.file!([ leaf ]) }.to raise_error(ActiveRecord::RecordInvalid)
      }.not_to change(Job, :count)

      expect(root.reload).to be_pending
      expect(leaf.reload).to be_pending
      expect(JobDependency.count).to eq(0)
    end

    it "materializes an Epic-only proposal without creating child Jobs" do
      epic_proposal = proposal(
        slug: "epic-marble",
        title: "Marble backlog",
        body: "A place for proposals to stand upright.",
        kind: "epic"
      )

      job_count = Job.count
      expect {
        described_class.new(user: user, repository: repository).file!([ epic_proposal ])
      }.to change(Epic, :count).by(1)
      expect(Job.count).to eq(job_count)

      epic = epic_proposal.reload.epic
      expect(epic).to have_attributes(
        repository: repository,
        title: "Marble backlog",
        description: "A place for proposals to stand upright."
      )
      expect(epic_proposal).to be_confirmed
    end

    it "rejects archived repositories before filing proposals" do
      repository.archive!
      job_proposal = proposal(slug: "job-hidden", title: "Hidden job")

      expect {
        expect {
          described_class.new(user: user, repository: repository).file!([ job_proposal ])
        }.to raise_error(ArgumentError, /repository acme\/widgets is archived/)
      }.to change(Job, :count).by(0).and change(Epic, :count).by(0)

      expect(job_proposal.reload).to be_proposed
    end

    it "materializes a Job proposal under its target Epic" do
      epic = Factories.epic(user: user, repository: repository, title: "Forum")
      job_proposal = proposal(
        slug: "job-labels",
        title: "Add labels",
        body: "The columns are tired of guessing.",
        kind: "job",
        target_epic: epic
      )

      expect {
        described_class.new(user: user, repository: repository).file!([ job_proposal ])
      }.to change(Job, :count).by(1)

      job = job_proposal.reload.job
      expect(job).to have_attributes(
        repository: repository,
        epic: epic,
        kind: "direct",
        issue_title: "Add labels",
        issue_body: "The columns are tired of guessing."
      )
    end

    it "materializes a Job proposal without an Epic when no target Epic is set" do
      job_proposal = proposal(
        slug: "job-standalone",
        title: "Standalone inscription",
        kind: "job"
      )

      described_class.new(user: user, repository: repository).file!([ job_proposal ])

      expect(job_proposal.reload.job.epic).to be_nil
    end

    describe "media_ids" do
      def whiteboard_snapshot(chat_session:)
        Whiteboard::Snapshot.create!(
          chat_session: chat_session,
          name: "My snapshot",
          scene_json: { "elements" => [{ "id" => "abc" }], "appState" => {} },
          snapshot_kind: "manual",
          element_count: 1
        )
      end

      def chat_image_document(chat_session:)
        doc = Document.new(kind: "file", attachable: user, user: user)
        doc.file.attach(io: StringIO.new("pixels"), filename: "photo.png", content_type: "image/png")
        doc.save!
        ChatAttachment.create!(
          chat_session: chat_session,
          attachable: doc,
          suppress_header_broadcast: true
        )
        doc
      end

      it "creates a pending_snapshot Document for each snapshot:ID media ref" do
        snapshot = whiteboard_snapshot(chat_session: session)
        job_proposal = proposal(
          slug: "media-snap",
          title: "Snappy job",
          media_ids: ["snapshot:#{snapshot.id}"]
        )

        described_class.new(user: user, repository: repository).file!([ job_proposal ])

        job = job_proposal.reload.job
        expect(job.job_attachments.count).to eq(1)
        attachment = job.job_attachments.first
        expect(attachment).to have_attributes(
          kind: "pending_snapshot",
          title: "My snapshot",
          source_url: "snapshot:#{snapshot.id}"
        )
        expect(attachment.content_cache).to include("abc")
      end

      it "creates a file Document for each chat_image:ID media ref by re-associating the blob" do
        doc = chat_image_document(chat_session: session)
        job_proposal = proposal(
          slug: "media-img",
          title: "Image job",
          media_ids: ["chat_image:#{doc.id}"]
        )

        described_class.new(user: user, repository: repository).file!([ job_proposal ])

        job = job_proposal.reload.job
        expect(job.job_attachments.count).to eq(1)
        attachment = job.job_attachments.first
        expect(attachment).to have_attributes(
          kind: "file",
          title: doc.title,
          source_url: "chat_image:#{doc.id}"
        )
        expect(attachment.file.blob).to eq(doc.file.blob)
      end

      it "skips a snapshot media ref silently when the snapshot was deleted after proposal creation" do
        snapshot = whiteboard_snapshot(chat_session: session)
        job_proposal = proposal(
          slug: "media-missing-snap",
          title: "Missing snapshot job",
          media_ids: ["snapshot:#{snapshot.id}"]
        )
        snapshot.destroy!

        expect {
          described_class.new(user: user, repository: repository).file!([ job_proposal ])
        }.not_to raise_error

        expect(job_proposal.reload.job.job_attachments).to be_empty
      end

      it "skips a chat_image media ref silently when the document was deleted after proposal creation" do
        doc = chat_image_document(chat_session: session)
        job_proposal = proposal(
          slug: "media-missing-img",
          title: "Missing image job",
          media_ids: ["chat_image:#{doc.id}"]
        )
        doc.file.purge
        ChatAttachment.where(attachable: doc).destroy_all
        doc.destroy!

        expect {
          described_class.new(user: user, repository: repository).file!([ job_proposal ])
        }.not_to raise_error

        expect(job_proposal.reload.job.job_attachments).to be_empty
      end
    end
  end
end
