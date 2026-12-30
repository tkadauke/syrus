require "rails_helper"

RSpec.describe Workflows::MainGrader do
  include ActiveJob::TestHelper

  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) do
    Factories.repository(
      user: user,
      main_branch_health_enabled: true,
      main_branch_repair_enabled: true
    )
  end
  let(:job) do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "main_grader",
      issue_title: "main_grader:abc123",
      issue_number: nil
    )
  end
  let(:sha) { "abc123def456" }
  let(:repo_url) { "https://api.github.com/repos/#{repository.slug}" }

  def stub_current_head
    stub_request(:get, "#{repo_url}/git/refs/heads/#{repository.default_branch}")
      .to_return(body: { object: { sha: sha } }.to_json, headers: { "Content-Type" => "application/json" })
  end

  describe "chain" do
    it "materializes prepare → builder_fanout → grader_fanout → grader_collect" do
      workflow = described_class.instantiate(job: job, artifacts: { "main_sha" => sha })

      required = %w[ prepare builder_fanout grader_fanout grader_collect ]
      expect(workflow.steps.order(:position).pluck(:kind).select { |kind| required.include?(kind) }).to eq(required)
      expect(workflow.trigger_kind).to eq("main_grader")
    end

    it "honors repository-level prepare disablement" do
      repository.update!(prepare_enabled: false)

      workflow = described_class.instantiate(job: job, artifacts: { "main_sha" => sha })

      kinds = workflow.steps.order(:position).pluck(:kind)
      expect(kinds).not_to include("prepare")
      required = %w[ builder_fanout grader_fanout grader_collect ]
      expect(kinds.select { |kind| required.include?(kind) }).to eq(required)
      expect(workflow.artifact("prepare_skipped_reason")).to eq("repository_configuration")
    end

    it "stores the main_sha in artifacts" do
      workflow = described_class.instantiate(job: job, artifacts: { "main_sha" => sha })

      expect(workflow.artifact("main_sha")).to eq(sha)
    end

    it "uses the runs queue" do
      expect(described_class.queue_name).to eq(:runs)
    end
  end

  describe ".after_success" do
    let(:workflow) { described_class.instantiate(job: job, artifacts: { "main_sha" => sha }) }

    it "updates grader_health to healthy" do
      described_class.after_success(workflow)

      expect(repository.reload.grader_health).to eq("healthy")
    end

    context "landing parity" do
      let(:selection) do
        { "name" => "rspec", "target_label" => "//:grade/rspec", "required" => true, "affected" => true,
          "target_fingerprints" => { "command_fingerprint" => "c", "environment_fingerprint" => "e" } }
      end

      def land_with_manifest(targets)
        landing = Workflows::AutoMerge.instantiate(job: job)
        landing.set_artifact!(LandingValidationManifest::ARTIFACT_KEY, "head_sha" => "pre-merge", "targets" => targets)
        job.update_column(:landed_sha, sha)
      end

      it "attributes selected targets to matching pre-merge evidence without changing health" do
        land_with_manifest([ { "name" => "rspec", "target_label" => "//:grade/rspec", "required" => true, "outcome" => "passed", "source" => "ran", "command_fingerprint" => "c", "environment_fingerprint" => "e" } ])
        workflow.set_artifact!(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY, [ selection ])

        described_class.after_success(workflow)

        expect(workflow.reload.artifact(LandingValidationManifest::PARITY_ARTIFACT_KEY)).to include("status" => "matched", "manifest_sha" => "pre-merge")
        expect(repository.reload.grader_health).to eq("healthy")
      end

      it "records an explicit post-merge delta when the environment fingerprint differs" do
        land_with_manifest([ { "name" => "rspec", "target_label" => "//:grade/rspec", "required" => true, "outcome" => "passed", "command_fingerprint" => "c", "environment_fingerprint" => "other" } ])
        workflow.set_artifact!(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY, [ selection ])

        described_class.after_success(workflow)

        parity = workflow.reload.artifact(LandingValidationManifest::PARITY_ARTIFACT_KEY)
        expect(parity["status"]).to eq("delta")
        expect(parity["deltas"].first).to include("reason" => "environment_fingerprint_changed")
      end

      it "records no_manifest when the commit was not landed by Syrus" do
        workflow.set_artifact!(Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY, [ selection ])

        described_class.after_success(workflow)

        expect(workflow.reload.artifact(LandingValidationManifest::PARITY_ARTIFACT_KEY)).to include("status" => "no_manifest")
      end
    end

    it "records last_graded_sha when the workflow settles healthy" do
      described_class.after_success(workflow)

      expect(repository.reload.last_graded_sha).to eq(sha)
    end

    it "preserves broken health from an unaffected required target" do
      record_target_health!("//cli:grade/tests", status: "failed")
      workflow.set_artifact!(
        Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY,
        [
          target_selection("app-tests", "//app:grade/tests", affected: true),
          target_selection("cli-tests", "//cli:grade/tests", affected: false)
        ]
      )

      described_class.after_success(workflow)

      repository.reload
      expect(repository.grader_health).to eq("broken")
      expect(repository.last_graded_sha).to eq(sha)
      expect(MainBranchHealth::HealthCheck.last.grader_failed_names).to eq([ "cli-tests" ])
    end

    it "preserves unknown health from an unaffected required target" do
      workflow.set_artifact!(
        Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY,
        [
          target_selection("app-tests", "//app:grade/tests", affected: true),
          target_selection("cli-tests", "//cli:grade/tests", affected: false)
        ]
      )

      described_class.after_success(workflow)

      repository.reload
      expect(repository.grader_health).to eq("unknown")
      expect(repository.last_graded_sha).to eq(sha)
      expect(MainBranchHealth::HealthCheck.last.grader_health).to eq("unknown")
    end

    it "links the created health check record to the workflow" do
      described_class.after_success(workflow)

      check = MainBranchHealth::HealthCheck.last
      expect(check.workflow).to eq(workflow)
    end

    it "closes the anchor Job" do
      described_class.after_success(workflow)

      expect(job.reload.state).to eq("closed")
    end

    it "resumes paused landing when graders recover with healthy CI" do
      repository.update!(grader_health: "broken", ci_health: "healthy", landing_paused: true)

      described_class.after_success(workflow)

      expect(repository.reload).not_to be_landing_paused
      expect(Notification.where(user: user, kind: "main_recovered")).to be_present
    end

    it "does not supersede a preflight repair when health is unchanged" do
      repository.update!(grader_health: "healthy", ci_health: "healthy")
      repair = Factories.job_record(repository: repository, kind: "direct", issue_number: nil,
                                    system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR, issue_title: Job::MAIN_BRANCH_REPAIR_TITLE)
      Workflows::MainBranchRepair.instantiate(job: repair)

      described_class.after_success(workflow)

      expect(repair.reload).not_to be_closed
    end

    it "keeps landing paused when graders recover while CI remains unknown" do
      repository.update!(landing_paused: true, grader_health: "unknown", ci_health: "unknown")

      described_class.after_success(workflow)

      expect(repository.reload).to be_landing_paused
      expect(Notification.where(user: user, kind: "main_recovered")).to be_empty
    end

    it "resumes landing when graders recover and CI is explicitly not configured" do
      repository.update!(landing_paused: true, grader_health: "unknown", ci_health: "not_configured")

      described_class.after_success(workflow)

      expect(repository.reload).not_to be_landing_paused
    end
  end

  describe ".after_fail" do
    let(:workflow) { described_class.instantiate(job: job, artifacts: { "main_sha" => sha }) }

    it "updates grader_health to broken" do
      create_failed_required_grader!(workflow)

      described_class.after_fail(workflow)

      expect(repository.reload.grader_health).to eq("broken")
    end

    it "does not mark main broken when output showed passing tests but exit_code was null" do
      repository.update!(grader_health: "healthy", ci_health: "healthy")
      create_failed_required_grader!(workflow, details: { "exit_code" => nil, "output" => "120 examples, 0 failures" })

      described_class.after_fail(workflow)
      expect(repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR)).to be_empty

      expect(repository.reload.grader_health).to eq("inconclusive")
      expect(MainBranchHealth::HealthCheck.last.grader_health).to eq("inconclusive")
    end

    it "does not mark main broken for blank results from several graders" do
      repository.update!(grader_health: "healthy", ci_health: "healthy")
      %w[a b c].each { |n| create_failed_required_grader!(workflow, name: n, details: { "exit_code" => nil, "output" => "" }) }

      described_class.after_fail(workflow)

      expect(repository.reload.grader_health).to eq("inconclusive")
    end

    it "decides from runner-observed facts, so lock-contention text in test output still marks main broken" do
      repository.update!(grader_health: "healthy", ci_health: "healthy")
      create_failed_required_grader!(workflow, details: { "output" => "SQLite3::BusyException: database is locked" })

      described_class.after_fail(workflow)

      expect(repository.reload.grader_health).to eq("broken")
    end

    it "records last_graded_sha when the workflow settles broken" do
      create_failed_required_grader!(workflow)

      described_class.after_fail(workflow)

      expect(repository.reload.last_graded_sha).to eq(sha)
    end

    it "records the failing grader names in the health-check history" do
      create_failed_required_grader!(workflow, name: "rspec")

      described_class.after_fail(workflow)

      check = MainBranchHealth::HealthCheck.last
      expect(check.source).to eq("grader_workflow")
      expect(check.grader_health).to eq("broken")
      expect(check.grader_failed_names).to eq([ "rspec" ])
    end

    it "links the created health check record to the workflow" do
      create_failed_required_grader!(workflow)

      described_class.after_fail(workflow)

      check = MainBranchHealth::HealthCheck.last
      expect(check.workflow).to eq(workflow)
    end

    it "settles setup failures as inconclusive and prevents the next poll from re-enqueueing the SHA" do
      repository.update!(grader_health: "healthy", ci_health: "healthy")

      described_class.after_fail(workflow)

      repository.reload
      expect(repository.grader_health).to eq("inconclusive")
      expect(repository.last_graded_sha).to eq(sha)

      check = MainBranchHealth::HealthCheck.last
      expect(check).to have_attributes(
        workflow: workflow,
        sha: sha,
        grader_health: "inconclusive",
        grader_failed_names: nil
      )

      stub_current_head
      stub_request(:get, %r{\A#{Regexp.escape(repo_url)}/commits/#{sha}/check-runs(?:\?.*)?\z}).to_return(
        body: { check_runs: [ { name: "CI", status: "completed", conclusion: "success" } ] }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

      expect {
        PollMainBranchHealthJob.perform_now(repository.id)
      }.not_to have_enqueued_job(MainGraderWorkflowJob)
    end

    it "leaves grader_health unknown and retries when a required grader is interrupted by worker death" do
      repository.update!(grader_health: "unknown", ci_health: "healthy")
      grader_step = create_failed_required_grader!(workflow, name: "rspec")
      create_failed_run!(grader_step, agent_outcome: "worker_died")

      expect {
        described_class.after_fail(workflow)
      }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha)

      expect(Notification.where(user: user, kind: %w[main_broken main_inconclusive])).to be_empty
      expect(repository.reload.grader_health).to eq("unknown")
      check = MainBranchHealth::HealthCheck.last
      expect(check.grader_health).to eq("unknown")
      expect(check.grader_failed_names).to eq([ "rspec" ])
      expect(check.workflow).to eq(workflow)
    end

    it "preserves a non-default health branch when retrying an interrupted grader" do
      workflow.set_artifact!("health_branch", "develop")
      grader_step = create_failed_required_grader!(workflow, name: "rspec")
      create_failed_run!(grader_step, agent_outcome: "worker_died")

      expect {
        described_class.after_fail(workflow)
      }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha, base_branch: "develop")

      expect(MainBranchHealth::HealthCheck.last.branch).to eq("develop")
    end

    it "marks timed-out required graders inconclusive instead of broken" do
      repository.update!(grader_health: "unknown", ci_health: "not_configured")
      create_failed_required_grader!(
        workflow,
        name: "coverage",
        details: {
          "exit_code" => Steps::Grader::TIMEOUT_EXIT_CODE,
          "timed_out" => true
        }
      )

      expect {
        described_class.after_fail(workflow)
      }.not_to have_enqueued_job(MainGraderWorkflowJob)

      expect(repository.reload.grader_health).to eq("inconclusive")
      expect(repository.main_health).to eq("inconclusive")
      expect(Notification.where(user: user, kind: "main_inconclusive")).to be_present

      check = MainBranchHealth::HealthCheck.last
      expect(check.grader_health).to eq("inconclusive")
      expect(check.grader_failed_names).to eq([ "coverage" ])
    end

    it "keeps timed-out required graders inconclusive even when the repository opts in" do
      repository.update!(
        grader_health: "unknown",
        ci_health: "not_configured",
        treat_grader_timeouts_as_failures: true
      )
      create_failed_required_grader!(
        workflow,
        name: "coverage",
        details: { "exit_code" => Steps::Grader::TIMEOUT_EXIT_CODE, "timed_out" => true }
      )

      described_class.after_fail(workflow)
      expect(repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR)).to be_empty

      expect(repository.reload.grader_health).to eq("inconclusive")
      expect(MainBranchHealth::HealthCheck.last.grader_health).to eq("inconclusive")
    end

    it "does not infer a timeout from test-runner output when the runner observed a real exit" do
      repository.update!(grader_health: "unknown", ci_health: "not_configured")
      create_failed_required_grader!(
        workflow,
        name: "react-tests",
        details: {
          "exit_code" => 1,
          "timed_out" => false,
          "output" => "Error: Test timed out in 5000ms."
        }
      )

      described_class.after_fail(workflow)
      expect(Notification.where(user: user, kind: "main_broken")).to be_present

      expect(repository.reload.grader_health).to eq("broken")

      check = MainBranchHealth::HealthCheck.last
      expect(check.grader_health).to eq("broken")
      expect(check.grader_failed_names).to eq([ "react-tests" ])
    end

    it "does not treat an explicit 124 exit as inconclusive when timeout metadata is false" do
      repository.update!(grader_health: "unknown", ci_health: "not_configured")
      create_failed_required_grader!(
        workflow,
        name: "tests",
        details: {
          "exit_code" => Steps::Grader::TIMEOUT_EXIT_CODE,
          "timed_out" => false
        }
      )

      described_class.after_fail(workflow)
      expect(Notification.where(user: user, kind: "main_broken")).to be_present

      expect(repository.reload.grader_health).to eq("broken")
    end

    it "does not record another unknown result or retry when the SHA already has a conclusive grader result" do
      repository.update!(ci_health: "not_configured", grader_health: "healthy")
      MainBranchHealth::HealthCheck.record_grader_workflow(repository: repository, sha: sha, grader_health: "healthy")
      grader_step = create_failed_required_grader!(workflow, name: "coverage")
      create_failed_run!(grader_step, agent_outcome: "worker_died")

      expect {
        expect {
          described_class.after_fail(workflow)
        }.not_to have_enqueued_job(MainGraderWorkflowJob)
      }.not_to change(MainBranchHealth::HealthCheck, :count)

      expect(Notification.where(user: user, kind: %w[main_broken main_inconclusive main_recovered])).to be_empty
      expect(repository.reload.grader_health).to eq("healthy")
      expect(job.reload.state).to eq("closed")
    end

    it "closes the anchor Job" do
      described_class.after_fail(workflow)

      expect(job.reload.state).to eq("closed")
    end

    it "alerts the owner when health transitions to broken" do
      repository.update!(grader_health: "healthy", ci_health: "healthy")
      create_failed_required_grader!(workflow)

      described_class.after_fail(workflow)
      expect(Notification.where(user: user, kind: "main_broken")).to be_present
    end

    it "reconciles repair jobs when graders settle after CI already broke main" do
      repository.update!(
        last_health_checked_sha: sha,
        last_ci_evaluated_sha: sha,
        ci_health: "broken",
        grader_health: "unknown"
      )
      MainBranchHealth::HealthCheck.record_ci_poll(
        repository: repository,
        sha: sha,
        ci_health: "broken",
        ci_failed_checks: [ { name: "RSpec", url: "https://github.com/check/1" } ]
      )
      create_failed_required_grader!(workflow)

      stub_current_head
      described_class.after_fail(workflow)
      expect(repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR)).to be_present
    end

    it "does not repeat the alert when grader health was already broken" do
      repository.update!(grader_health: "broken")
      create_failed_required_grader!(workflow)

      described_class.after_fail(workflow)
      expect(Notification.where(user: user, kind: "main_broken")).to be_empty
    end
  end

  def create_failed_required_grader!(workflow, name: "rspec", details: {})
    workflow.steps.create!(
      kind: "grader",
      position: 1,
      state: "failed",
      details: {
        "name" => name,
        "required" => true,
        "exit_code" => 1,
        "output" => "1 example, 1 failure"
      }.merge(details)
    )
  end

  def create_failed_run!(step, agent_outcome:)
    step.runs.create!(
      job: job,
      user: user,
      trigger_kind: step.workflow.trigger_kind,
      agent_provider: step.workflow.agent_provider,
      state: "failed",
      agent_outcome: agent_outcome
    )
  end

  def target_selection(name, target_label, affected:)
    {
      "name" => name,
      "required" => true,
      "target_label" => target_label,
      "affected" => affected,
      "reason" => affected ? "own source scope matched a changed file" : "no matching files changed",
      "target_fingerprints" => {
        "input_fingerprint" => "input-#{name}",
        "command_fingerprint" => "command-#{name}",
        "environment_fingerprint" => "environment-#{name}"
      }
    }
  end

  def record_target_health!(target_label, status:)
    TargetHealthRecorder.record!(
      repository: repository,
      target_label: target_label,
      project_id: TargetGraph::ROOT_PROJECT_ID,
      commit_sha: "previous123",
      input_fingerprint: "input-cli-tests",
      command_fingerprint: "command-cli-tests",
      environment_fingerprint: "environment-cli-tests",
      status: status,
      checked_at: 1.minute.ago
    )
  end
end
