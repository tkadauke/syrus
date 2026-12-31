require "rails_helper"

RSpec.describe JobDependency do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  after { RepoDeploymentStagesReader.clear_cache! }

  def issue_job(number)
    Job.create!(user: user, repository: repository, issue_number: number)
  end

  def stub_deployment_stages
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - name: staging
          label: Staging
          tag: staging
        - name: production
          label: Production
          tag: production
    YAML
  end

  it "serializes creates, edits and removals with a repair of the dependent Job" do
    job = issue_job(1)
    dependency = described_class.new(job:, depends_on_job: issue_job(2), source: "manual")
    writes = [ -> { dependency.save! }, -> { dependency.update!(satisfaction_mode: "landed") }, -> { dependency.destroy! } ]
    writes.each do |write|
      described_class.transaction do
        expect(Syrus::LockOrder::Checker.holds?(job)).to be_falsey
        write.call
        expect(Syrus::LockOrder::Checker.holds?(job)).to be(true)
      end
    end
  end

  # Separate after_save_commit and after_destroy_commit lines for the same
  # method used to leave only the destroy one registered.
  it "rechecks the dependent Job's start blocks when a dependency is added, changed, or removed" do
    job = Factories.job_record(repository: repository, issue_number: 1)
    upstream = issue_job(2)
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    intent = workflow.work_unit.work_intent

    dependency = described_class.create!(job: job, depends_on_job: upstream, source: "manual")
    expect(intent.reload.wait_details).to include("blocked_by_job_ids" => [ upstream.id ])

    replacement = issue_job(3)
    dependency.update!(depends_on_job: replacement)
    expect(intent.reload.wait_details).to include("blocked_by_job_ids" => [ replacement.id ])

    expect { dependency.destroy! }.to change { workflow.first_step.runs.count }.from(0).to(1)
  end

  it "rejects self references" do
    job = issue_job(1)
    dependency = described_class.new(job: job, depends_on_job: job, source: "manual")

    expect(dependency).not_to be_valid
    expect(dependency.errors[:depends_on_job]).to be_present
  end

  # Inside one Epic the landing graph has a single node. Only the Job
  # graph can reject the cycle, even if both validations use the same field.
  [ false, true ].each do |same_epic|
    context(same_epic ? "within an Epic" : "between separate Jobs") do
      let(:cycle_epic) { Factories.epic(repository: repository) if same_epic }

      def cycle_job(number)
        Factories.job_record(repository: repository, issue_number: number, epic: cycle_epic)
      end

      it "rejects a direct cycle" do
        a = cycle_job(1)
        b = cycle_job(2)
        described_class.create!(job: a, depends_on_job: b, source: "manual")

        dependency = described_class.new(job: b, depends_on_job: a, source: "manual")

        expect(dependency).not_to be_valid
        expect(dependency.errors[:depends_on_job]).to be_present
      end

      it "rejects an indirect cycle" do
        a = cycle_job(1)
        b = cycle_job(2)
        c = cycle_job(3)
        described_class.create!(job: a, depends_on_job: b, source: "manual")
        described_class.create!(job: b, depends_on_job: c, source: "manual")

        dependency = described_class.new(job: c, depends_on_job: a, source: "manual")

        expect(dependency).not_to be_valid
        expect(dependency.errors[:depends_on_job]).to be_present
      end
    end
  end

  # NY28 (decided A): an Epic lands as one unit, after every prerequisite
  # outside it has landed. A cycle through the Epic as a whole deadlocks even
  # when the Job graph alone has none (LandingUnitCycle.lean).
  describe "cycles through an Epic as one landing unit" do
    let(:epic) { Factories.epic(user: user, repository: repository) }

    def epic_job(number)
      Job.create!(user: user, repository: repository, issue_number: number, epic: epic)
    end

    it "rejects an Epic child depending on an outside Job that depends on another child" do
      a = epic_job(1)
      c = epic_job(3)
      b = issue_job(2)
      described_class.create!(job: c, depends_on_job: a, source: "manual")
      described_class.create!(job: b, depends_on_job: a, source: "manual")

      dependency = described_class.new(job: c, depends_on_job: b, source: "manual")

      expect(dependency).not_to be_valid
      expect(dependency.errors[:depends_on_job].join).to include(epic.slug, b.slug)
    end

    # Regression: the cycle check ran only when a dependency was saved, so
    # moving a Job into (or out of) an Epic could close a unit cycle through
    # dependencies already stored. Here the Epic waits for B (A -> B) and B
    # for C; moving C into the Epic makes B wait for the Epic too.
    it "rejects moving a Job into an Epic when that closes a unit cycle" do
      a = epic_job(1)
      b = issue_job(2)
      c = issue_job(3)
      described_class.create!(job: a, depends_on_job: b, source: "manual")
      described_class.create!(job: b, depends_on_job: c, source: "manual")

      expect(c.update(epic: epic)).to be(false)
      expect(c.errors.where(:epic, :landing_unit_cycle, epic: epic.slug)).to be_present
      expect(c.reload.epic_id).to be_nil
    end

    it "rejects moving a Job out of an Epic when that closes a unit cycle" do
      a = epic_job(1)
      c = epic_job(3)
      d = epic_job(4)
      described_class.create!(job: a, depends_on_job: c, source: "manual")
      described_class.create!(job: c, depends_on_job: d, source: "manual")

      # Out of the Epic, C waits for the Epic (via D) and the Epic for C (via A).
      expect(c.update(epic: nil)).to be(false)
      expect(c.reload.epic_id).to eq(epic.id)
    end

    it "still lets a Job join an Epic when no cycle follows" do
      a = epic_job(1)
      b = issue_job(2)
      c = issue_job(3)
      described_class.create!(job: a, depends_on_job: b, source: "manual")

      expect(c.update(epic: epic)).to be(true)
    end

    it "rejects an outside Job depending on an Epic child when the Epic already waits for it" do
      a = epic_job(1)
      c = epic_job(3)
      b = issue_job(2)
      described_class.create!(job: c, depends_on_job: a, source: "manual")
      described_class.create!(job: c, depends_on_job: b, source: "manual")

      dependency = described_class.new(job: b, depends_on_job: a, source: "manual")

      expect(dependency).not_to be_valid
      expect(dependency.errors[:depends_on_job].join).to include(epic.slug, b.slug)
    end

    it "rejects an outside Job depending on the Epic itself when the Epic waits for it" do
      c = epic_job(3)
      b = issue_job(2)
      described_class.create!(job: c, depends_on_job: b, source: "manual")

      dependency = described_class.new(job: b, depends_on_epic: epic, source: "manual")

      expect(dependency).not_to be_valid
      expect(dependency.errors[:depends_on_epic].join).to include(epic.slug, b.slug)
    end

    it "accepts an outside Job between two Epic children when the Epic does not wait for it" do
      a = epic_job(1)
      c = epic_job(3)
      b = issue_job(2)
      described_class.create!(job: c, depends_on_job: a, source: "manual")

      expect(described_class.new(job: b, depends_on_job: a, source: "manual")).to be_valid
      expect(described_class.new(job: b, depends_on_job: c, source: "manual")).to be_valid
    end

    it "keeps accepting the linear chain inside one Epic" do
      a = epic_job(1)
      c = epic_job(3)

      expect(described_class.new(job: c, depends_on_job: a, source: "manual")).to be_valid
    end
  end

  describe "pending (unresolved) rows" do
    it "accepts a row with unresolved fields and no depends_on_job" do
      job = issue_job(1)
      dep = described_class.new(job: job, unresolved_owner: "acme",
                                unresolved_repo: "widgets", unresolved_number: 42,
                                source: "parsed")
      expect(dep).to be_valid
      dep.save!
      expect(dep).to be_pending
      expect(dep.unresolved_slug).to eq("acme/widgets#42")
    end

    it "rejects a row with neither depends_on_job nor unresolved fields" do
      job = issue_job(1)
      dep = described_class.new(job: job, source: "parsed")
      expect(dep).not_to be_valid
    end

    it "rejects a row with both depends_on_job and unresolved fields" do
      a = issue_job(1)
      b = issue_job(2)
      dep = described_class.new(job: a, depends_on_job: b,
                                unresolved_owner: "x", unresolved_repo: "y", unresolved_number: 3,
                                source: "parsed")
      expect(dep).not_to be_valid
    end

    it "rejects a pending row with partial unresolved fields" do
      job = issue_job(1)
      dep = described_class.new(job: job, unresolved_owner: "acme", source: "parsed")
      expect(dep).not_to be_valid
    end

    it "promotes a pending row to resolved via #resolve!" do
      job = issue_job(1)
      target = issue_job(42)
      dep = described_class.create!(job: job, unresolved_owner: repository.owner,
                                    unresolved_repo: repository.name, unresolved_number: 42,
                                    source: "parsed")

      dep.resolve!(depends_on_job: target)
      expect(dep.reload).to be_resolved
      expect(dep.depends_on_job).to eq(target)
      expect(dep.unresolved_owner).to be_nil
      expect(dep.unresolved_number).to be_nil
    end

    it "scopes pending vs resolved correctly" do
      a = issue_job(1)
      b = issue_job(2)
      resolved = described_class.create!(job: a, depends_on_job: b, source: "manual")
      pending = described_class.create!(job: a, unresolved_owner: "x",
                                        unresolved_repo: "y", unresolved_number: 99,
                                        source: "parsed")

      expect(described_class.resolved).to include(resolved)
      expect(described_class.resolved).not_to include(pending)
      expect(described_class.pending).to include(pending)
      expect(described_class.pending).not_to include(resolved)
    end

    it "resolves pending Epic issue references through #referenced_epic" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/#{repository.owner}/#{repository.name}/issues/99",
        state: "done",
        done_at: Time.current
      )
      job = issue_job(1)
      dependency = described_class.create!(
        job: job,
        unresolved_owner: repository.owner,
        unresolved_repo: repository.name,
        unresolved_number: 99,
        source: "parsed"
      )

      expect(dependency.referenced_epic).to eq(epic)
      expect(dependency).to be_dependency_succeeded
    end

    it "classifies actionable and orphaned pending proposal references" do
      chat = ChatSession.create!(user: user, repository: repository)
      actionable = ChatProposal.create!(chat_session: chat, slug: "still-proposed", title: "Still proposed", body: "Wait.")
      orphaned = ChatProposal.create!(chat_session: chat, slug: "withdrawn", title: "Withdrawn", body: "Gone.", state: "withdrawn")
      job = issue_job(1)

      actionable_dependency = described_class.create!(job: job, unresolved_chat_proposal: actionable, source: "manual")
      orphaned_dependency = described_class.create!(job: job, unresolved_chat_proposal: orphaned, source: "manual")

      expect(actionable_dependency.pending_reference_kind).to eq("proposal")
      expect(actionable_dependency.pending_reference_state).to eq("actionable")
      expect(orphaned_dependency.pending_reference_kind).to eq("proposal")
      expect(orphaned_dependency.pending_reference_state).to eq("orphaned")
    end
  end

  describe "explicit Epic targets" do
    it "accepts depends_on_epic as a single target" do
      job = issue_job(1)
      epic = Factories.epic(user: user, repository: repository)

      dependency = described_class.new(job: job, depends_on_epic: epic, source: "manual")

      expect(dependency).to be_valid
      expect(dependency).not_to be_pending
    end

    it "rejects rows with multiple targets set" do
      job = issue_job(1)
      target = issue_job(2)
      epic = Factories.epic(user: user, repository: repository)

      dependency = described_class.new(job: job, depends_on_job: target, depends_on_epic: epic, source: "manual")

      expect(dependency).not_to be_valid
      expect(dependency.errors[:base]).to be_present
    end

    it "checks dependency success from the target Epic state" do
      job = issue_job(1)
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      dependency = described_class.create!(job: job, depends_on_epic: epic, source: "manual")

      expect(dependency).not_to be_dependency_succeeded

      epic.override_state!("done")

      expect(dependency.reload).to be_dependency_succeeded
    end
  end

  describe "#dependency_succeeded?" do
    it "keeps success-mode dependencies blocked when the target Job is cancelled" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "cancelled")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual")

      expect(dependency.satisfaction_mode).to eq("success")
      expect(dependency).not_to be_dependency_succeeded
      expect(dependent.failed_dependencies_for_execution).to contain_exactly(dependency)
    end

    it "treats closed-mode dependencies as satisfied when the target Job is cancelled" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "cancelled")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "closed"
      )

      expect(dependency).to be_dependency_succeeded
      expect(dependency).to be_execution_dependency_satisfied
      expect(dependent.unsatisfied_dependencies).to be_empty
      expect(dependent.failed_dependencies_for_execution).to be_empty
    end

    it "keeps closed-mode dependencies blocked while the target Job is still open" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "queued")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "closed"
      )

      expect(dependency).not_to be_dependency_succeeded
      expect(dependency).not_to be_execution_dependency_satisfied
      expect(dependent.unsatisfied_dependencies).to contain_exactly(dependency)
      expect(dependent.failed_dependencies_for_execution).to be_empty
    end

    it "treats an approved dependency in the same Epic as satisfied" do
      epic = Factories.epic(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 10, state: "approved")
      dependent = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 11, state: "queued")

      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual")

      expect(dependency).to be_dependency_succeeded
    end

    it "treats a landing dependency in the same Epic as satisfied" do
      epic = Factories.epic(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 10, state: "landing")
      dependent = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 11, state: "queued")

      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual")

      expect(dependency).to be_dependency_succeeded
    end

    it "does not treat an approved dependency from a different Epic as satisfied" do
      upstream_epic = Factories.epic(user: user, repository: repository)
      dependent_epic = Factories.epic(user: user, repository: repository)
      prerequisite = Factories.job_record(user: user, repository: repository, epic: upstream_epic, issue_number: 10, state: "approved")
      dependent = Factories.job_record(user: user, repository: repository, epic: dependent_epic, issue_number: 11, state: "queued")

      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual")

      expect(dependency).not_to be_dependency_succeeded
    end

    context "with an open PR on a prerequisite" do
      let(:prerequisite) do
        Factories.job_record(repository:, issue_number: 10, state: "implemented", branch_name: "syrus/parent", pr_number: 10)
      end
      let(:dependent) { Factories.job_record(repository:, issue_number: 11) }
      let(:dependency) { described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual") }

      let!(:parent_run) do
        prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)
      end

      it "keeps execution ready through approval and landing while strict success waits for closure" do
        %w[implemented approved landing].each do |state|
          prerequisite.update_column(:state, state)
          expect(dependency.reload).to be_execution_dependency_satisfied
          expect(dependency).not_to be_dependency_succeeded
        end

        prerequisite.update_columns(state: "closed", closure_reason: "pr_merged")
        expect(dependency.reload).to be_dependency_succeeded
      end

      it "keeps a cross-Epic Job edge ready without bypassing the derived Epic gate" do
        prerequisite.update!(epic: Factories.epic(repository:, state: "in_progress"))
        dependent.update!(epic: Factories.epic(repository:, state: "in_progress"))

        %w[implemented approved landing].each do |state|
          prerequisite.update_column(:state, state)
          expect(dependency.reload).to be_execution_dependency_satisfied
          expect(dependency).not_to be_dependency_succeeded
          expect(dependent.reload).not_to be_dependencies_satisfied_for_execution
          expect(dependent.effective_base_branch).to eq(prerequisite.branch_name)
        end
      end

      %i[pr_number branch_name head_sha].each do |field|
        it "blocks execution without #{field} throughout approval and landing" do
          record = field == :head_sha ? parent_run : prerequisite
          record.update_column(field, nil)

          %w[implemented approved landing].each do |state|
            prerequisite.update_column(:state, state)
            expect(dependency.reload).not_to be_execution_dependency_satisfied
          end
        end
      end

      it "preserves the implemented-only shortcut across repositories" do
        dependent.update_column(:repository_id, Factories.repository(user:).id)
        expect(dependency).to be_execution_dependency_satisfied
        %w[approved landing].each do |state|
          prerequisite.update_column(:state, state)
          expect(dependency.reload).not_to be_execution_dependency_satisfied
        end
      end

      it "stops execution after withdrawal and fails permanently on unsuccessful closure" do
        prerequisite.update_column(:approval_withdrawn_at, Time.current)
        expect(dependency).not_to be_execution_dependency_satisfied
        expect(dependency).not_to be_dependency_terminal_unsuccessful_for_execution

        prerequisite.update_columns(state: "closed", closure_reason: "pr_closed")
        expect(dependency.reload).not_to be_execution_dependency_satisfied
        expect(dependency).to be_dependency_terminal_unsuccessful_for_execution
      end
    end

    it "keeps landed dependencies blocked until a successful close has durable landing evidence" do
      prerequisite = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 10,
        state: "implemented",
        branch_name: "syrus/parent",
        pr_number: 10
      )
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual", satisfaction_mode: "landed")

      %w[implemented approved landing].each do |state|
        prerequisite.update_column(:state, state)
        expect(dependency.reload).not_to be_execution_dependency_satisfied
      end

      prerequisite.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: nil)
      expect(dependency.reload).not_to be_execution_dependency_satisfied
      expect(dependency).not_to be_dependency_terminal_unsuccessful_for_execution
      expect(dependent.reload.failed_dependencies_for_execution).to be_empty

      prerequisite.update!(landed_sha: "b" * 40)
      expect(dependency.reload).to be_execution_dependency_satisfied
      expect(dependency).to be_dependency_succeeded
    end

    it "does not accept approval-only or unsuccessful terminal outcomes as landed" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_approved")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual", satisfaction_mode: "landed")

      prerequisite.update_column(:landed_sha, "b" * 40)
      expect(dependency.reload).not_to be_execution_dependency_satisfied
      expect(dependency).to be_dependency_terminal_unsuccessful_for_execution

      prerequisite.update_columns(closure_reason: "cancelled", landed_sha: nil)
      expect(dependency.reload).not_to be_execution_dependency_satisfied
      expect(dependent.reload.failed_dependencies_for_execution).to contain_exactly(dependency)

      prerequisite.update_column(:closure_reason, "rejected")
      expect(dependency.reload).to be_dependency_terminal_unsuccessful_for_execution
    end

    it "accepts a genuine no-changes close without requiring a landed SHA" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "not_needed", landed_sha: nil)
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual", satisfaction_mode: "landed")

      expect(dependency).to be_execution_dependency_satisfied
      expect(dependency).to be_dependency_succeeded
    end

    # The closure-reason registry renamed no_changes to not_needed, and a
    # one-off backfill (run by an admin) rewrites stored rows. Until it runs,
    # a Job closed as no_changes stopped satisfying its landed dependents and
    # read as a terminally unsuccessful prerequisite (F170). Readers compare
    # the normalized reason.
    it "treats a stored legacy no_changes close as the not_needed it now means" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 12, state: "closed", landed_sha: nil)
      prerequisite.update_columns(closure_reason: "no_changes")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 13, state: "queued")

      dependency = described_class.create!(job: dependent, depends_on_job: prerequisite, source: "manual", satisfaction_mode: "landed")

      expect(dependency).to be_dependency_succeeded
      expect(JobDependency::SatisfactionModes.for(dependency).terminal_unsuccessful_for_execution?).to be(false)
    end

    it "rejects landed dependencies on Epic targets" do
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
      epic = Factories.epic(user: user, repository: repository, state: "done")

      dependency = described_class.new(job: dependent, depends_on_epic: epic, source: "manual", satisfaction_mode: "landed")

      expect(dependency).not_to be_valid
      expect(dependency.errors[:depends_on_job]).to be_present
    end

    it "keeps deployment-stage dependencies blocked before the matching stage status exists" do
      stub_deployment_stages
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_merged")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(dependency).not_to be_dependency_succeeded
      expect(dependency).not_to be_execution_dependency_satisfied
      expect(dependent.failed_dependencies_for_execution).to be_empty
    end

    it "satisfies deployment-stage dependencies after the matching stage status is recorded" do
      stub_deployment_stages
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_merged")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
      dependency = described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      JobDeploymentStageStatus.create!(job: prerequisite, stage_name: "production", reached_at: Time.current)
      expect(dependency.reload).not_to be_dependency_succeeded

      JobDeploymentStageStatus.create!(job: prerequisite, stage_name: "staging", reached_at: Time.current)

      expect(dependency.reload).to be_dependency_succeeded
      expect(dependency).to be_execution_dependency_satisfied
      expect(dependent.reload).to be_dependencies_satisfied
    end

    it "uses preloaded deployment-stage statuses when checking satisfaction" do
      stub_deployment_stages
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_merged")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
      described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
      JobDeploymentStageStatus.create!(job: prerequisite, stage_name: "staging", reached_at: Time.current)
      dependency = described_class.includes(depends_on_job: :deployment_stage_statuses).find_by!(job: dependent)

      deployment_stage_queries = 0
      subscriber = lambda do |_name, _started, _finished, _id, payload|
        sql = payload[:sql].to_s
        deployment_stage_queries += 1 if sql.match?(/\ASELECT/i) && sql.include?("job_deployment_stage_statuses")
      end

      satisfied = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        dependency.dependency_succeeded?
      end

      expect(satisfied).to be(true)
      expect(deployment_stage_queries).to eq(0)
    end

    it "does not use the implemented open-PR shortcut for deployment-stage dependencies" do
      stub_deployment_stages
      prerequisite = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 10,
        state: "implemented",
        branch_name: "syrus/parent",
        pr_number: 10
      )
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(dependency).not_to be_dependency_succeeded
      expect(dependency).not_to be_execution_dependency_satisfied
    end

    it "rejects deployment-stage dependencies on unknown stages" do
      stub_deployment_stages
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_merged")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.new(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "qa"
      )

      expect(dependency).not_to be_valid
      expect(dependency.errors[:required_deployment_stage_name]).to be_present
      dependency.required_deployment_stage_name = "staging"
      expect(dependency).to be_valid
    end

    it "rejects deployment-stage dependencies when the upstream repository has no deployment stages configured" do
      RepoDeploymentStagesReader.clear_cache!(repository)
      stub_repository_content(repository, files: {})
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "pr_merged")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.new(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(dependency).not_to be_valid
      expect(dependency.errors[:required_deployment_stage_name]).to be_present
    end

    it "rejects deployment-stage dependencies on Epic targets and unresolved references" do
      stub_deployment_stages
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")
      epic = Factories.epic(user: user, repository: repository)

      epic_dependency = described_class.new(
        job: dependent,
        depends_on_epic: epic,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )
      pending_dependency = described_class.new(
        job: dependent,
        unresolved_owner: repository.owner,
        unresolved_repo: repository.name,
        unresolved_number: 10,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(epic_dependency).not_to be_valid
      expect(epic_dependency.errors[:depends_on_job]).to be_present
      expect(pending_dependency).not_to be_valid
      expect(pending_dependency.errors[:depends_on_job]).to be_present
    end

    it "treats unsuccessful upstream closure as failed for deployment-stage dependencies" do
      stub_deployment_stages
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 10, state: "closed", closure_reason: "cancelled")
      dependent = Factories.job_record(user: user, repository: repository, issue_number: 11, state: "queued")

      dependency = described_class.create!(
        job: dependent,
        depends_on_job: prerequisite,
        source: "manual",
        satisfaction_mode: "deployment_stage",
        required_deployment_stage_name: "staging"
      )

      expect(dependent.failed_dependencies_for_execution).to contain_exactly(dependency)
    end
  end

  describe "linear chain enforcement within an epic" do
    let(:epic) { Factories.epic(user: user, repository: repository) }

    def epic_job(number)
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: number, state: "queued")
    end

    it "accepts a linear chain (each job depends on the previous one)" do
      a = epic_job(1)
      b = epic_job(2)
      c = epic_job(3)
      described_class.create!(job: b, depends_on_job: a, source: "manual")
      dep = described_class.new(job: c, depends_on_job: b, source: "manual")

      expect(dep).to be_valid
    end

    it "rejects a fork (upstream job already has a downstream in the same epic)" do
      a = epic_job(1)
      b = epic_job(2)
      c = epic_job(3)
      described_class.create!(job: b, depends_on_job: a, source: "manual")

      dep = described_class.new(job: c, depends_on_job: a, source: "manual")

      expect(dep).not_to be_valid
      expect(dep.errors[:base]).to be_present
    end

    it "rejects a merge (job already has an upstream in the same epic)" do
      a = epic_job(1)
      b = epic_job(2)
      c = epic_job(3)
      described_class.create!(job: c, depends_on_job: a, source: "manual")

      dep = described_class.new(job: c, depends_on_job: b, source: "manual")

      expect(dep).not_to be_valid
      expect(dep.errors[:base]).to be_present
    end

    it "rejects a new job with no dependency on the chain tail when non-first" do
      a = epic_job(1)
      b = epic_job(2)
      c = epic_job(3)
      described_class.create!(job: b, depends_on_job: a, source: "manual")

      # C tries to connect to A (not the chain tail B) — fork from A
      dep = described_class.new(job: c, depends_on_job: a, source: "manual")

      expect(dep).not_to be_valid
      expect(dep.errors[:base]).to be_present
    end

    it "enforces linearity" do
      a = epic_job(1)
      b = epic_job(2)
      c = epic_job(3)
      described_class.create!(job: b, depends_on_job: a, source: "manual")

      expect(described_class.new(job: c, depends_on_job: a, source: "manual")).not_to be_valid
    end

    it "does not enforce linearity for cross-epic dependencies" do
      other_epic = Factories.epic(user: user, repository: repository)
      a = Factories.job_record(user: user, repository: repository, epic: other_epic, issue_number: 10, state: "queued")
      b = epic_job(2)
      c = epic_job(3)
      described_class.create!(job: c, depends_on_job: b, source: "manual")

      # dep from b to a is cross-epic — no fork/merge enforcement
      dep = described_class.new(job: b, depends_on_job: a, source: "manual")

      expect(dep).to be_valid
    end

    it "does not enforce linearity for pending (unresolved) dependencies" do
      _a = epic_job(1)
      b = epic_job(2)
      described_class.create!(job: b, unresolved_owner: "acme", unresolved_repo: "x", unresolved_number: 99, source: "parsed")

      dep = described_class.new(job: b, unresolved_owner: "acme", unresolved_repo: "x", unresolved_number: 100, source: "parsed")
      # pending rows have no depends_on_job_id, so linearity check is skipped
      expect(dep.valid?).to be true
    end
  end

  describe "Epic dependency derivation" do
    it "creates a derived EpicDependency for cross-Epic Job dependencies" do
      upstream_epic = Factories.epic(user: user, repository: repository)
      dependent_epic = Factories.epic(user: user, repository: repository)
      upstream = Job.create!(user: user, repository: repository, issue_number: 100, epic: upstream_epic)
      dependent = Job.create!(user: user, repository: repository, issue_number: 101, epic: dependent_epic)

      expect {
        described_class.create!(job: dependent, depends_on_job: upstream, source: "manual")
      }.to change(EpicDependency, :count).by(1)

      edge = EpicDependency.last
      expect(edge).to have_attributes(
        epic: dependent_epic,
        depends_on_epic: upstream_epic,
        derived: true
      )
    end

    it "collapses an explicit edge with a derived edge and restores the derived gate when needed" do
      upstream_epic = Factories.epic(user: user, repository: repository, title: "Stone quarry")
      dependent_epic = Factories.epic(user: user, repository: repository, title: "Forum restoration")
      alternate_epic = Factories.epic(user: user, repository: repository, title: "Timber yard")
      upstream = Job.create!(user: user, repository: repository, issue_number: 102, epic: upstream_epic)
      alternate = Job.create!(user: user, repository: repository, issue_number: 103, epic: alternate_epic)
      dependent = Job.create!(user: user, repository: repository, issue_number: 104, epic: dependent_epic)
      job_dependency = described_class.create!(job: dependent, depends_on_job: upstream, source: "manual")

      expect(dependent_epic.dependencies.reload.sole).to be_derived

      explicit = dependent_epic.dependencies.create!(depends_on_epic: upstream_epic, derived: false)

      expect(dependent_epic.dependencies.reload.sole).to eq(explicit)

      job_dependency.update!(depends_on_job: alternate)

      expect(dependent_epic.dependencies.reload).to contain_exactly(
        explicit,
        have_attributes(depends_on_epic: alternate_epic, derived: true)
      )

      explicit.destroy!

      expect(dependent_epic.dependencies.reload).to contain_exactly(
        have_attributes(depends_on_epic: alternate_epic, derived: true)
      )
    end

    it "preserves a derived gate when its overlapping explicit edge is removed" do
      upstream_epic = Factories.epic(user: user, repository: repository)
      dependent_epic = Factories.epic(user: user, repository: repository)
      upstream = Job.create!(user: user, repository: repository, issue_number: 105, epic: upstream_epic)
      dependent = Job.create!(user: user, repository: repository, issue_number: 106, epic: dependent_epic)
      described_class.create!(job: dependent, depends_on_job: upstream, source: "manual")
      explicit = dependent_epic.dependencies.create!(depends_on_epic: upstream_epic, derived: false)

      explicit.destroy!

      expect(dependent_epic.dependencies.reload.sole).to have_attributes(
        depends_on_epic: upstream_epic,
        derived: true
      )
    end

    it "removes the derived edge when its last child Job dependency is removed" do
      upstream_epic = Factories.epic(user: user, repository: repository)
      dependent_epic = Factories.epic(user: user, repository: repository)
      upstream = Job.create!(user: user, repository: repository, issue_number: 107, epic: upstream_epic)
      dependent = Job.create!(user: user, repository: repository, issue_number: 108, epic: dependent_epic)
      dependency = described_class.create!(job: dependent, depends_on_job: upstream, source: "manual")

      expect {
        dependency.destroy!
      }.to change { dependent_epic.dependencies.reload.count }.from(1).to(0)
    end

    it "does not derive an EpicDependency inside the same Epic" do
      epic = Factories.epic(user: user, repository: repository)
      upstream = Job.create!(user: user, repository: repository, issue_number: 110, epic: epic)
      dependent = Job.create!(user: user, repository: repository, issue_number: 111, epic: epic)

      expect {
        described_class.create!(job: dependent, depends_on_job: upstream, source: "manual")
      }.not_to change(EpicDependency, :count)
    end

    it "derives the EpicDependency when a pending JobDependency resolves" do
      upstream_epic = Factories.epic(user: user, repository: repository)
      dependent_epic = Factories.epic(user: user, repository: repository)
      upstream = Job.create!(user: user, repository: repository, issue_number: 120, epic: upstream_epic)
      dependent = Job.create!(user: user, repository: repository, issue_number: 121, epic: dependent_epic)
      dependency = described_class.create!(job: dependent,
                                           unresolved_owner: repository.owner,
                                           unresolved_repo: repository.name,
                                           unresolved_number: upstream.issue_number,
                                           source: "parsed")

      expect {
        dependency.resolve!(depends_on_job: upstream)
      }.to change(EpicDependency, :count).by(1)
    end
  end
  # Only approving clears approval_withdrawn_at. A Job whose approval was
  # withdrawn and whose PR was then merged on GitHub (or emergency-landed, or
  # closed with no changes) is succeeded and still marked withdrawn; its
  # dependents were neither satisfied nor terminally failed, so they waited
  # forever (formal/SyrusModel/Kernel/Dependencies.lean closed_undecided_before).
  describe "an upstream Job that succeeded after its approval was withdrawn" do
    %w[success landed].each do |mode|
      it "satisfies a #{mode} dependency" do
        job = issue_job(1)
        upstream = issue_job(2)
        dependency = described_class.create!(job: job, depends_on_job: upstream, source: "manual", satisfaction_mode: mode)
        upstream.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "a" * 40,
                                approval_withdrawn_at: 1.hour.ago)

        expect(dependency.reload.execution_dependency_satisfied?).to be true
        expect(dependency.dependency_terminal_unsuccessful_for_execution?).to be false
      end
    end

    it "still blocks a ready-but-unfinished upstream whose approval was withdrawn" do
      job = issue_job(1)
      upstream = issue_job(2)
      dependency = described_class.create!(job: job, depends_on_job: upstream, source: "manual")
      upstream.update_columns(state: "implemented", pr_number: 7, branch_name: "b", approval_withdrawn_at: 1.hour.ago)
      upstream.runs.create!(trigger_kind: "initial", agent_provider: upstream.agent_provider, head_sha: "c" * 40)

      expect(dependency.reload.execution_dependency_satisfied?).to be false
    end
  end
end
