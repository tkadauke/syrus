require "rails_helper"

RSpec.describe MainHealthChangedService, :ci_only do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  # New repositories no longer opt in to main-branch monitoring, repair, or
  # work-blocking, so this spec turns them on explicitly.
  let(:repository) do
    Factories.repository(
      user: user,
      main_branch_health_enabled: true,
      main_branch_repair_enabled: true,
      main_branch_repair_blocks_work: true
    )
  end
  let(:github_client) { instance_double(GithubClient) }

  before do
    allow(GithubClient).to receive(:for).and_return(github_client)
    allow(github_client).to receive(:branch_head_sha) { repository.reload.last_health_checked_sha }
  end

  describe ".on_health_change!" do
    it "logs a warning with the repository slug and health states" do
      repository.update!(ci_health: "broken")

      # allow other warn calls (e.g. from StepDispatcher for the fix job's workflow)
      allow(Rails.logger).to receive(:warn)
      expect(Rails.logger).to receive(:warn).with(
        include("MainHealthChangedService", repository.slug, "main_health=broken", "ci_health=broken")
      ).at_least(:once)

      described_class.on_health_change!(repository)
    end

    it "spawns no repair job when health is unknown" do
      expect {
        described_class.on_health_change!(repository)
      }.not_to change { repository.jobs.count }
    end

    it "ignores health changes when main branch health checking is disabled" do
      repository.update!(main_branch_health_enabled: false, ci_health: "broken")
      allow(Rails.logger).to receive(:info)

      expect {
        described_class.on_health_change!(repository)
      }.not_to change { repository.reload.landing_paused }

      expect(repository.jobs.where(kind: "direct")).to be_empty
    end

    context "when main_health transitions to broken" do
      before { settle_main_health!(repository) }

      it "sets repository.landing_paused to true" do
        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.reload.landing_paused }.from(false).to(true)
      end

      it "is idempotent when landing_paused is already true" do
        repository.update!(landing_paused: true)
        expect {
          described_class.on_health_change!(repository)
        }.not_to raise_error
        expect(repository.reload.landing_paused).to be true
      end

      it "stamps active queued workflows with main_broken artifact" do
        job = Factories.job(repository: repository)
        workflow = job.latest_workflow
        workflow.update_columns(state: "queued")

        described_class.on_health_change!(repository)

        expect(workflow.reload.artifact("main_broken")).to be true
      end

      it "records queued no-run WorkUnits as main-health blocked" do
        job = Factories.job_record(user: user, repository: repository, state: "queued")
        workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

        described_class.on_health_change!(repository)

        expect(workflow.work_unit.reload).to have_attributes(
          state: "blocked",
          blocked_reason: "main_branch_health"
        )
        expect(workflow.work_unit.blocked_details).to include(
          "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
          "repository_slug" => repository.slug
        )
      end

      it "does not record an unrelated work-gate veto as a main-health block" do
        job = Factories.job_record(user: user, repository: repository, state: "queued")
        workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
        unrelated = Syrus::Plugin::WorkPolicy::Veto.new(
          reason: :resource_safety,
          message: "Maintenance is in progress."
        )
        allow(WorkGates).to receive(:evaluate).and_return(WorkGates::Result.new(vetoes: [ unrelated ]))

        described_class.on_health_change!(repository)

        expect(workflow.work_unit.reload).to be_queued
        expect(workflow.work_unit.blocked_details).to be_blank
      end

      it "stamps active running workflows with main_broken artifact" do
        job = Factories.job(repository: repository)
        workflow = job.latest_workflow
        workflow.update_columns(state: "running")

        described_class.on_health_change!(repository)

        expect(workflow.reload.artifact("main_broken")).to be true
      end

      it "does not stamp terminal workflows" do
        job = Factories.job(repository: repository)
        workflow = job.latest_workflow
        workflow.update_columns(state: "succeeded", finished_at: Time.current)

        described_class.on_health_change!(repository)

        expect(workflow.reload.artifact("main_broken")).to be_nil
      end

      it "does not stamp workflows belonging to other repositories" do
        other_repo = Factories.repository(user: user)
        job = Factories.job(repository: other_repo)
        workflow = job.latest_workflow
        workflow.update_columns(state: "running")

        described_class.on_health_change!(repository)

        expect(workflow.reload.artifact("main_broken")).to be_nil
      end

      it "spawns an urgent-priority direct Job to fix the broken main when repair jobs block work" do
        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job).to have_attributes(
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          priority: "urgent",
          kind: "direct",
          state: "queued"
        )
        expect(fix_job.issue_body).to include(
          "Current health:",
          "- CI: broken",
          "- Graders: healthy",
          "Diagnostic logs are attached to this Job"
        )
      end

      it "spawns a high-priority direct Job when repair jobs do not block other work" do
        repository.update!(main_branch_repair_blocks_work: false)

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job).to have_attributes(
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          priority: "high",
          kind: "direct",
          state: "queued"
        )
        run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == RunJob }
        expect(run_jobs.last[:priority]).to eq(Job::PRIORITY_TO_SQ["high"])
      end

      it "keeps landing unpaused and creates a high-priority repair Job under isolate-unrelated-failures policy" do
        repository.update!(risk_profile: "standard", main_branch_repair_blocks_work: false)

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(repository.reload.landing_paused).to be(false)
        expect(fix_job).to have_attributes(
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          priority: "high",
          state: "queued"
        )
        run_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == RunJob }
        expect(run_jobs.last[:priority]).to eq(Job::PRIORITY_TO_SQ["high"])
      end

      it "does not leave a triaging repair Job behind when workflow dispatch fails" do
        allow(StepDispatcher).to receive(:start_workflow).and_raise(RuntimeError, "dispatch interrupted")

        expect {
          described_class.on_health_change!(repository)
        }.to raise_error(RuntimeError, "dispatch interrupted")

        expect(repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR)).to be_empty
      end

      it "does not spawn a fix Job when the broken health target is stale" do
        allow(github_client).to receive(:branch_head_sha).and_return("newer-default-branch-sha")

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        expect(PollMainBranchHealthJob).to have_been_enqueued.with(repository.id)
      end

      it "spawns a fix Job as soon as a settled CI failure is available" do
        repository.update!(
          last_health_checked_sha: "wait123def456",
          last_ci_evaluated_sha: "wait123def456",
          ci_health: "broken",
          grader_health: "unknown"
        )
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: "wait123def456",
          ci_health: "broken",
          ci_failed_checks: [
            { name: "RSpec", url: "https://github.com/tkadauke/syrus/actions/runs/42" }
          ]
        )

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        status = MainHealthChangedService.new(repository.reload).repair_status
        expect(status).to include(blocked_reason: "active", can_request: false, can_spawn: false)
      end

      it "still waits when main is broken but no settled broken signal has been recorded" do
        repository.update!(
          last_health_checked_sha: "wait123def456",
          last_ci_evaluated_sha: nil,
          ci_health: "broken",
          grader_health: "unknown"
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        status = MainHealthChangedService.new(repository.reload).repair_status
        expect(status).to include(blocked_reason: "waiting_for_health_signals", can_request: true, can_spawn: false)
      end

      it "waits when the repository still says CI is broken but the captured CI row for the SHA is healthy" do
        repository.update!(
          last_health_checked_sha: "wait123def456",
          last_ci_evaluated_sha: "wait123def456",
          ci_health: "broken",
          grader_health: "unknown"
        )
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: "wait123def456",
          ci_health: "healthy",
          ci_failed_checks: []
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        status = MainHealthChangedService.new(repository.reload).repair_status
        expect(status).to include(blocked_reason: "waiting_for_health_signals", can_request: true, can_spawn: false)
      end

      it "waits when the repository still says graders are broken but the captured grader workflow for the SHA is healthy" do
        repository.update!(
          last_health_checked_sha: "wait123def456",
          last_ci_evaluated_sha: "wait123def456",
          ci_health: "healthy",
          grader_health: "broken"
        )
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          sha: "wait123def456",
          grader_health: "healthy",
          grader_failed_names: []
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        status = MainHealthChangedService.new(repository.reload).repair_status
        expect(status).to include(blocked_reason: "waiting_for_health_signals", can_request: true, can_spawn: false)
      end

      it "allows a manual fix Job while waiting for settled health signals" do
        repository.update!(
          last_health_checked_sha: "wait123def456",
          last_ci_evaluated_sha: "wait123def456",
          ci_health: "broken",
          grader_health: "unknown"
        )
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: "wait123def456",
          ci_health: "broken",
          ci_failed_checks: [
            { name: "RSpec", url: "https://github.com/tkadauke/syrus/actions/runs/42" }
          ]
        )

        expect {
          described_class.ensure_repair_job!(repository, force: true)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job).to have_attributes(
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          state: "queued"
        )
      end

      it "attaches captured CI failure details to the fix Job" do
        settle_main_health!(
          repository,
          sha: "abc123def456",
          ci_health: "broken",
          grader_health: "healthy",
          ci_failed_checks: [
            {
              name: "RSpec",
              conclusion: "failure",
              summary: "RSpec failed",
              log: "expected status 200",
              url: "https://github.com/tkadauke/syrus/actions/runs/42"
            }
          ]
        )

        described_class.on_health_change!(repository)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job.issue_body).to include(
          "Main branch health is broken for #{repository.slug}.",
          "Default branch: #{repository.default_branch}",
          "Commit: abc123def456"
        )
        expect(fix_job.issue_body).not_to include("expected status 200")

        summary = fix_job.job_attachments.find { |attachment| attachment.filename == "main-health-abc123def456-summary.md" }
        ci_logs = fix_job.job_attachments.find { |attachment| attachment.filename == "main-health-abc123def456-ci.md" }
        expect(summary.file.download).to include("CI failed: RSpec")
        expect(ci_logs.file.download).to include(
          "RSpec",
          "RSpec failed",
          "expected status 200",
          "https://github.com/tkadauke/syrus/actions/runs/42"
        )
      end

      it "attaches captured grader failure details to the fix Job" do
        grader_job = Job.create!(
          user: user,
          repository: repository,
          kind: "main_grader",
          issue_title: "main_grader:def456abc123",
          issue_number: nil
        )
        grader_workflow = Workflows::MainGrader.instantiate(
          job: grader_job,
          artifacts: { "main_sha" => "def456abc123" }
        )
        grader_workflow.set_artifact!("iterations", [
          [
            {
              "name" => "rspec",
              "status" => "failed",
              "required" => true,
              "exit_code" => 1,
              "output" => "expected docker script to pass"
            }
          ]
        ])
        settle_main_health!(
          repository,
          workflow: grader_workflow,
          sha: "def456abc123",
          ci_health: "not_configured",
          grader_health: "broken",
          grader_failed_names: [ "coverage", "rspec" ]
        )

        described_class.on_health_change!(repository)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job.issue_body).to include(
          "Commit: def456abc123",
          "tmp/attachments/main-health-def456abc123-graders.md"
        )
        expect(fix_job.issue_body).not_to include("expected docker script to pass")

        grader_logs = fix_job.job_attachments.find { |attachment| attachment.filename == "main-health-def456abc123-graders.md" }
        expect(grader_logs.file.download).to include(
          grader_workflow.slug,
          "coverage, rspec",
          "The main-branch health graders captured these results:",
          "expected docker script to pass"
        )
      end

      it "refreshes an existing repair Job when grader data lands after CI-only attachments were built" do
        sha = "abc123def999"
        repository.update!(
          last_health_checked_sha: sha,
          last_ci_evaluated_sha: sha,
          ci_health: "broken",
          grader_health: "broken"
        )
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: sha,
          ci_health: "broken",
          ci_failed_checks: [ { name: "e2e", conclusion: "failure" } ]
        )

        described_class.on_health_change!(repository)

        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job.issue_body).not_to include("tmp/attachments/main-health-abc123def999-graders.md")
        summary = fix_job.job_attachments.find { |attachment| attachment.filename == "main-health-abc123def999-summary.md" }
        expect(summary.file.download).to include(
          "main-health-abc123def999-graders.md: not written; no grader output was captured."
        )
        expect(fix_job.job_attachments.map(&:filename)).not_to include("main-health-abc123def999-graders.md")

        grader_job = Job.create!(
          user: user,
          repository: repository,
          kind: "main_grader",
          issue_title: "main_grader:#{sha}",
          issue_number: nil
        )
        grader_workflow = Workflows::MainGrader.instantiate(
          job: grader_job,
          artifacts: { "main_sha" => sha }
        )
        grader_workflow.set_artifact!("iterations", [
          [
            {
              "name" => "rspec-ci",
              "status" => "failed",
              "required" => true,
              "exit_code" => 1,
              "output" => "27 examples failed"
            }
          ]
        ])
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          workflow: grader_workflow,
          sha: sha,
          grader_health: "broken",
          grader_failed_names: [ "rspec-ci" ]
        )

        described_class.ensure_repair_job!(repository.reload)

        fix_job.reload
        expect(fix_job.issue_body).to include("tmp/attachments/main-health-abc123def999-graders.md")
        expect(fix_job.job_attachments.where(filename: "main-health-abc123def999-summary.md").count).to eq(1)
        grader_logs = fix_job.job_attachments.find { |attachment| attachment.filename == "main-health-abc123def999-graders.md" }
        expect(grader_logs.file.download).to include(
          grader_workflow.slug,
          "rspec-ci",
          "27 examples failed"
        )
      end

      it "refreshes stale repair context when the main-branch repair workflow starts" do
        sha = "def456abc999"
        repository.update!(
          last_health_checked_sha: sha,
          last_ci_evaluated_sha: sha,
          ci_health: "broken",
          grader_health: "broken"
        )
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: sha,
          ci_health: "broken",
          ci_failed_checks: [ { name: "e2e", conclusion: "failure" } ]
        )
        described_class.on_health_change!(repository)
        fix_job = repository.jobs.where(kind: "direct").last
        expect(fix_job.job_attachments.map(&:filename)).not_to include("main-health-def456abc999-graders.md")

        grader_job = Job.create!(
          user: user,
          repository: repository,
          kind: "main_grader",
          issue_title: "main_grader:#{sha}",
          issue_number: nil
        )
        grader_workflow = Workflows::MainGrader.instantiate(
          job: grader_job,
          artifacts: { "main_sha" => sha }
        )
        grader_workflow.set_artifact!("iterations", [
          [
            {
              "name" => "rspec-ci",
              "status" => "failed",
              "required" => true,
              "exit_code" => 1,
              "output" => "expected specs to pass"
            }
          ]
        ])
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          workflow: grader_workflow,
          sha: sha,
          grader_health: "broken",
          grader_failed_names: [ "rspec-ci" ]
        )

        Workflows::MainBranchRepair.instantiate(job: fix_job.reload)

        fix_job.reload
        expect(fix_job.issue_body).to include("tmp/attachments/main-health-def456abc999-graders.md")
        grader_logs = fix_job.job_attachments.find { |attachment| attachment.filename == "main-health-def456abc999-graders.md" }
        expect(grader_logs.file.download).to include("rspec-ci", "expected specs to pass")
      end

      it "does not spawn a fix Job when auto-repair is disabled" do
        repository.update!(main_branch_repair_enabled: false)

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        expect(repository.reload.landing_paused).to be true
      end

      it "does not spawn a second fix Job when a legacy title-matched fix Job is already open" do
        repository.jobs.create!(
          user: user,
          kind: "direct",
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high"
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }
      end

      it "does not spawn a second fix Job when an active repair Job already exists" do
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "repair in flight",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "running"
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }
      end

      it "surfaces a stale triaging repair Job instead of silently suppressing repeated broken signals" do
        repair_job = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "repair stuck in triage",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "urgent",
          state: "triaging"
        )
        repair_job.update_columns(updated_at: 45.minutes.ago)

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        expect(WorkEngine::ReconcileJob).to have_been_enqueued.with(
          source: "MainHealthChangedService#ensure_repair_job!",
          job_id: repair_job.id,
          workflow_id: nil,
          run_id: nil
        )
        expect(described_class.new(repository.reload).stuck_blocking_repair_job).to eq(repair_job)
      end

      it "does not spawn a second fix Job when a repair Job is waiting for review" do
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "repair awaiting review",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "implemented"
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }
      end

      it "reports blocked_reason 'waiting' for an implemented repair Job" do
        repair_job = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "repair awaiting review",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "implemented"
        )

        status = described_class.new(repository).repair_status
        expect(status).to include(blocked_reason: "waiting", blocking_job: repair_job)
      end

      it "reports blocked_reason 'landing' for an approved repair Job" do
        repair_job = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "repair approved",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "approved"
        )

        status = described_class.new(repository).repair_status
        expect(status).to include(blocked_reason: "landing", blocking_job: repair_job)
      end

      it "reports blocked_reason 'landing' for a landing repair Job" do
        repair_job = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "repair landing",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "landing"
        )

        status = described_class.new(repository).repair_status
        expect(status).to include(blocked_reason: "landing", blocking_job: repair_job)
      end

      it "spawns another fix Job while failed repair Jobs are below the cap" do
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "failed repair",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)
      end

      it "does not spawn another fix Job once failed repair Jobs hit the cap" do
        MainHealthChangedService::MAX_OPEN_FAILED_FIX_JOBS.times do |index|
          repository.jobs.create!(
            user: user,
            kind: "direct",
            system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
            issue_title: "failed repair #{index}",
            issue_body: "fixing main",
            agent_provider: "claude",
            priority: "high",
            state: "failed"
          )
        end

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        status = MainHealthChangedService.new(repository).repair_status
        expect(status).to include(
          failed_open_jobs_count: MainHealthChangedService::MAX_OPEN_FAILED_FIX_JOBS,
          blocked_reason: "failed_open_cap",
          can_request: false
        )
        expect(status[:failed_jobs].map(&:issue_title)).to contain_exactly("failed repair 0", "failed repair 1", "failed repair 2")
      end

      # Regression: failed repair Jobs stay open until someone closes them, so
      # three failures -- here all on since-fixed harness bugs -- stopped
      # automatic repair for good and main stayed broken.
      it "tries again once the failed repairs that hit the cap are no longer recent" do
        MainHealthChangedService::MAX_OPEN_FAILED_FIX_JOBS.times do |index|
          repository.jobs.create!(
            user: user, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
            issue_title: "old failed repair #{index}", issue_body: "fixing main",
            agent_provider: "claude", priority: "high", state: "failed",
            finished_at: (MainHealthChangedService::FAILED_FIX_JOB_CAP_WINDOW + 1.hour).ago
          )
        end

        expect(MainHealthChangedService.new(repository).repair_status).to include(failed_open_jobs_count: 0)
        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)
      end

      it "does not spawn another automatic fix Job for the same failed main SHA" do
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "failed repair",
          issue_body: "Main branch health is broken.\n\nCommit: abc123def456\n",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }

        status = MainHealthChangedService.new(repository.reload).repair_status
        expect(status).to include(
          blocked_reason: "failed_current_sha",
          can_request: false,
          can_spawn: false
        )
      end

      it "spawns another fix Job after main advances past a failed repair SHA" do
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "failed repair",
          issue_body: "Main branch health is broken.\n\nCommit: old123def456\n",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)
      end

      # Regression: a repair whose graders died with their worker failed, with
      # an auto-retry pending. A health signal two minutes later found no
      # blocking repair (the Job was failed, for an older SHA) and spawned a
      # second repair Job; the retry then relaunched the first. Two repairs ran
      # at once, each with a full preflight grader fan-out.
      # Regression: a repair still in preflight was closed every time main
      # moved, and a busy repository never kept one long enough for its agent
      # to start. While main is still broken the repair carries over to the
      # new head, and no second repair is opened beside it.
      it "carries a preflight repair over to a still-broken new head instead of superseding it" do
        stale = repository.jobs.create!(
          user: user, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "stale repair", issue_body: "Main branch health is broken.", agent_provider: "claude",
          priority: "high", state: "queued"
        )
        workflow = Workflow.create!(job: stale, trigger_kind: "main_branch_repair", state: "running", started_at: 10.minutes.ago)
        fanout = Step.create!(workflow: workflow, kind: "preflight_grader_fanout", position: 0, state: "succeeded")
        Step.create!(workflow: workflow, kind: "implement", position: 5, state: "queued")
        WorkflowSourceSnapshots.record!(workflow: workflow, creator_step: fanout, source_sha: "0" * 40,
                                        source_ref: "refs/heads/main", tree_sha: "t" * 40)
        head = repository.reload.last_health_checked_sha
        expect(repository).to be_main_health_broken

        described_class.supersede_stale_preflight_repairs!(repository, head_sha: head)
        expect(stale.reload).not_to be_closed

        expect { described_class.on_health_change!(repository) }
          .not_to(change { repository.jobs.where(kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count })
      end

      it "scopes a new repair's preflight to the graders failing on main" do
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository, sha: repository.reload.last_health_checked_sha,
          grader_health: "broken", grader_failed_names: %w[e2e-1-of-3 rspec-ci-2-of-4]
        )

        described_class.on_health_change!(repository)

        repair = repository.jobs.where(kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).order(:id).last
        expect(repair.latest_workflow.artifact("preflight_target_grader_names")).to eq(%w[e2e-1-of-3 rspec-ci-2-of-4])
      end

      it "does not spawn another fix Job while a failed repair has a pending auto-retry" do
        failed = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "failed repair",
          issue_body: "Main branch health is broken.\n\nCommit: old123def456\n",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )
        workflow = Workflow.create!(job: failed, trigger_kind: "main_branch_repair", state: "failed", finished_at: 1.minute.ago)
        AutoRetryAttempt.create!(
          job: failed, workflow: workflow, retry_kind: "retry_workflow", failure_classification: "worker_died",
          agent_provider: "claude", attempt_number: 1, scheduled_at: 2.minutes.from_now
        )

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.jobs.where(kind: "direct").count }
      end

      it "spawns a new fix Job when the previous one is closed" do
        closed_job = repository.jobs.create!(
          user: user,
          kind: "direct",
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "closed"
        )

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)
      end

      it "spawns a replacement fix Job when a repair Job is closed while main is still broken" do
        failed_repair = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "failed repair",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )

        expect {
          failed_repair.update!(state: "closed")
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        replacement = repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).order(:id).last
        expect(replacement).to have_attributes(
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          state: "queued",
          priority: "urgent"
        )
      end

      it "spawns a high-priority replacement fix Job when repair jobs do not block other work" do
        repository.update!(main_branch_repair_blocks_work: false)
        failed_repair = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "failed repair",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )

        expect {
          failed_repair.update!(state: "closed")
        }.to change { repository.jobs.where(kind: "direct").count }.by(1)

        replacement = repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).order(:id).last
        expect(replacement).to have_attributes(
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          state: "queued",
          priority: "high"
        )
      end

      it "does not immediately replace a closed repair Job under isolate-unrelated-failures policy" do
        repository.update!(risk_profile: "standard")
        failed_repair = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "operator cancelled repair",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "failed"
        )

        expect {
          failed_repair.update!(state: "closed", closure_reason: "operator_cancelled")
        }.not_to change { repository.jobs.where(kind: "direct").count }
      end

      it "does not immediately replace a conclusive no-change repair for the same SHA under strict policy" do
        repository.update!(risk_profile: "production")
        service = described_class.new(repository)
        ci_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :ci)
        grader_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :grader)
        repair = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "Main branch repair\nCommit: abc123def456\n" \
            "CI evidence fingerprint: #{ci_fingerprint}\nGrader evidence fingerprint: #{grader_fingerprint}",
          agent_provider: "claude",
          priority: "urgent",
          state: "closed",
          closure_reason: "preflight_passed"
        )

        expect {
          described_class.ensure_repair_job!(repository)
        }.not_to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }

        expect(repair.reload).to be_closed
      end

      it "allows a new repair for genuinely new evidence on the same SHA under strict policy" do
        repository.update!(risk_profile: "production")
        service = described_class.new(repository)
        ci_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :ci)
        grader_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :grader)
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "Main branch repair\nCommit: abc123def456\n" \
            "CI evidence fingerprint: #{ci_fingerprint}\nGrader evidence fingerprint: #{grader_fingerprint}",
          agent_provider: "claude",
          priority: "urgent",
          state: "closed",
          closure_reason: "preflight_passed"
        )
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: "abc123def456",
          ci_health: "broken",
          ci_failed_checks: [ { name: "new failing check", conclusion: "failure" } ]
        )

        expect {
          described_class.ensure_repair_job!(repository.reload)
        }.to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }.by(1)
      end

      it "does not replace a both-signals repair when stale CI reasserts before graders" do
        repository.update!(risk_profile: "production")
        settle_main_health!(
          repository,
          ci_health: "broken",
          grader_health: "broken",
          ci_failed_checks: [ { name: "RSpec", conclusion: "failure" } ],
          grader_failed_names: [ "rspec-ci" ]
        )
        service = described_class.new(repository)
        ci_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :ci)
        grader_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :grader)
        repair = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "Main branch repair\nCommit: abc123def456\n" \
            "CI evidence fingerprint: #{ci_fingerprint}\nGrader evidence fingerprint: #{grader_fingerprint}",
          agent_provider: "claude",
          priority: "urgent",
          state: "closed",
          closure_reason: "preflight_passed"
        )

        repository.update!(ci_health: "healthy", grader_health: "healthy")
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          sha: "abc123def456",
          grader_health: "healthy",
          grader_failed_names: []
        )
        repository.update!(ci_health: "broken", grader_health: "healthy")
        MainBranchHealth::HealthCheck.record_ci_poll(
          repository: repository,
          sha: "abc123def456",
          ci_health: "broken",
          ci_failed_checks: [ { name: "RSpec", conclusion: "failure" } ]
        )

        expect {
          described_class.ensure_repair_job!(repository.reload)
        }.not_to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }
        expect(repair.reload).to be_closed
      end

      it "allows a new grader workflow with the same failed names on the same SHA" do
        repository.update!(risk_profile: "production")
        original_workflow = Factories.job(repository: repository).latest_workflow
        settle_main_health!(
          repository,
          ci_health: "healthy",
          grader_health: "broken",
          grader_failed_names: [ "rspec-ci" ],
          workflow: original_workflow
        )
        service = described_class.new(repository)
        ci_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :ci)
        grader_fingerprint = service.send(:repair_evidence_fingerprint, "abc123def456", signal: :grader)
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "Main branch repair\nCommit: abc123def456\n" \
            "CI evidence fingerprint: #{ci_fingerprint}\nGrader evidence fingerprint: #{grader_fingerprint}",
          agent_provider: "claude",
          priority: "urgent",
          state: "closed",
          closure_reason: "preflight_passed"
        )

        preflight_workflow = Factories.job(repository: repository).latest_workflow
        repository.update!(ci_health: "healthy", grader_health: "healthy")
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          workflow: preflight_workflow,
          sha: "abc123def456",
          grader_health: "healthy",
          grader_failed_names: []
        )
        repository.update!(grader_health: "broken")
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          workflow: original_workflow,
          sha: "abc123def456",
          grader_health: "broken",
          grader_failed_names: [ "rspec-ci" ]
        )

        expect {
          described_class.ensure_repair_job!(repository.reload)
        }.not_to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }

        new_workflow = Factories.job(repository: repository).latest_workflow
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          workflow: new_workflow,
          sha: "abc123def456",
          grader_health: "broken",
          grader_failed_names: [ "rspec-ci" ]
        )

        expect {
          described_class.ensure_repair_job!(repository.reload)
        }.to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }.by(1)
      end

      it "allows a new repair after a conclusive no-change result when main advances" do
        repository.update!(risk_profile: "production")
        repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
          issue_body: "Main branch repair\nCommit: old123",
          agent_provider: "claude",
          priority: "urgent",
          state: "closed",
          closure_reason: "preflight_passed"
        )

        expect {
          described_class.ensure_repair_job!(repository)
        }.to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }.by(1)
      end

      it "marks main healthy instead of spawning a replacement when a repair Job lands" do
        repair = repository.jobs.create!(
          user: user,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "landed repair",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "high",
          state: "landing"
        )

        allow(MainHealthChangedService).to receive(:repair_landed!)
        allow(MainHealthChangedService).to receive(:ensure_repair_job!)

        repair.close_with_reason!("pr_merged")

        expect(MainHealthChangedService).to have_received(:repair_landed!).with(repository, job: repair)
        expect(MainHealthChangedService).not_to have_received(:ensure_repair_job!)
      end

      it "does not spawn a replacement when an unrelated Job is closed" do
        unrelated = Factories.job_record(repository: repository, user: user, state: "failed")

        expect {
          unrelated.update!(state: "closed")
        }.not_to change { repository.jobs.where(kind: "direct").count }
      end

      it "emits a main_broken notification to the repository owner" do
        repository.update!(last_health_checked_sha: "abc123def456")

        expect {
          described_class.on_health_change!(repository)
        }.to change { Notification.count }.by(1)

        notification = Notification.last
        expect(notification).to have_attributes(
          user: user,
          kind: "main_broken"
        )
        expect(notification.body).to include(repository.slug, "CI", "abc123de")
      end

      it "creates only one visible main_broken notification for repeated checks at the same SHA and signals" do
        allow(ActionCable.server).to receive(:broadcast)

        expect {
          described_class.on_health_change!(repository)
          described_class.on_health_change!(repository.reload)
        }.to change { Notification.where(kind: "main_broken").count }.by(1)

        expect(ActionCable.server).to have_received(:broadcast).with(
          AppUserChannel.broadcasting_for(user),
          hash_including(type: "notification_created")
        ).once
      end

      it "creates a fresh main_broken notification when the broken SHA changes" do
        described_class.on_health_change!(repository)

        settle_main_health!(repository, sha: "def456abc123", ci_health: "broken")

        expect {
          described_class.on_health_change!(repository)
        }.to change { Notification.where(kind: "main_broken").count }.by(1)
      end

      it "keeps the same SHA and signals deduped after recovery" do
        described_class.on_health_change!(repository)

        repository.update!(ci_health: "healthy", grader_health: "healthy", landing_paused: true)
        described_class.on_health_change!(repository)
        settle_main_health!(repository, sha: "abc123def456", ci_health: "broken")

        expect {
          described_class.on_health_change!(repository)
        }.not_to change { Notification.where(kind: "main_broken").count }
      end

      it "includes failing grader signal in notification when grader_health is broken" do
        repository.update!(grader_health: "broken", ci_health: "broken")

        described_class.on_health_change!(repository)

        expect(Notification.last.body).to include("CI", "graders")
      end

      it "only includes CI in notification when only ci_health is broken" do
        repository.update!(ci_health: "broken", grader_health: "unknown")

        described_class.on_health_change!(repository)

        expect(Notification.last.body).to include("CI")
        expect(Notification.last.body).not_to include("graders")
      end

      it "does not emit a notification if repository has no owner user" do
        repository.update_columns(user_id: nil)

        expect {
          described_class.on_health_change!(repository.reload)
        }.not_to change { Notification.count }
      end
    end

    context "when main_health is healthy" do
      before { repository.update!(ci_health: "healthy", grader_health: "healthy") }

      it "does not pause landing" do
        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.reload.landing_paused }
      end

      it "does not spawn a fix Job" do
        expect {
          described_class.on_health_change!(repository)
        }.not_to change { Job.count }
      end

      it "emits a main_recovered notification instead of main_broken when landing was paused" do
        repository.update!(landing_paused: true)
        described_class.on_health_change!(repository)
        expect(Notification.last&.kind).to eq("main_recovered")
      end

      it "does not emit a recovered notification when landing was not paused" do
        described_class.on_health_change!(repository)
        expect(Notification.last).to be_nil
      end

      it "delegates to recovered! when landing is paused" do
        repository.update!(landing_paused: true)
        expect(described_class).to receive(:recovered!).with(repository)
        described_class.on_health_change!(repository)
      end

      it "does not delegate to recovered! when landing is not paused" do
        expect(described_class).not_to receive(:recovered!)
        described_class.on_health_change!(repository)
      end
    end

    context "when main_health is unknown" do
      it "does not pause landing" do
        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.reload.landing_paused }
      end

      it "does not spawn a fix Job" do
        expect {
          described_class.on_health_change!(repository)
        }.not_to change { Job.count }
      end

      it "does not delegate to recovered!" do
        expect(described_class).not_to receive(:recovered!)
        described_class.on_health_change!(repository)
      end

      it "does not resume repository landing when graders are healthy but CI is unknown" do
        repository.update!(landing_paused: true, ci_health: "unknown", grader_health: "healthy")

        expect(described_class).not_to receive(:recovered!)
        described_class.on_health_change!(repository)
      end

      it "resumes repository landing once graders are healthy and CI is explicitly not configured" do
        repository.update!(landing_paused: true, ci_health: "not_configured", grader_health: "healthy")

        expect(described_class).to receive(:recovered!).with(repository)
        described_class.on_health_change!(repository)
      end
    end

    context "when main_health is inconclusive" do
      before { repository.update!(ci_health: "not_configured", grader_health: "inconclusive") }

      it "does not pause landing or spawn an auto-fix Job" do
        expect {
          described_class.on_health_change!(repository)
        }.not_to change { repository.reload.landing_paused }

        expect(repository.jobs.where(kind: "direct")).to be_empty
      end

      it "clears a stale repository health hold from previous inconclusive behavior" do
        repository.update!(landing_paused: true)

        expect {
          described_class.on_health_change!(repository)
        }.to change { repository.reload.landing_paused }.from(true).to(false)
      end

      it "restarts WorkUnit-blocked queued workflows left held by previous inconclusive behavior" do
        job = Factories.job_record(repository: repository, state: "queued")
        blocked_workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
        blocked_workflow.work_unit.block!(reason: "main_branch_health", details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON })
        repository.update!(landing_paused: true)

        allow(WorkUnits::Launcher).to receive(:start!)
        described_class.on_health_change!(repository)

        expect(WorkUnits::Launcher).to have_received(:start!).with(blocked_workflow)
      end

      it "emits a main_inconclusive notification" do
        repository.update!(last_health_checked_sha: "abc123def456")

        expect {
          described_class.on_health_change!(repository)
        }.to change { Notification.count }.by(1)

        notification = Notification.last
        expect(notification).to have_attributes(user: user, kind: "main_inconclusive")
        expect(notification.body).to include(repository.slug, "abc123de", "inconclusive")
      end

      it "does not stamp active workflows as main_broken" do
        job = Factories.job(repository: repository)
        workflow = job.latest_workflow
        workflow.update_columns(state: "running")

        described_class.on_health_change!(repository)

        expect(workflow.reload.artifact("main_broken")).to be_nil
      end
    end

    it "does not auto-spawn another repair after a no-progress stop for the same checked SHA" do
      sha = "abc1234567890000000000000000000000000000"
      repository.update!(
        main_branch_health_enabled: true,
        main_branch_repair_enabled: true,
        ci_health: "healthy",
        grader_health: "broken",
        last_health_checked_sha: sha
      )
      repository.jobs.create!(
        user: repository.user,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "Fix broken main branch",
        issue_body: "Commit: #{sha}",
        agent_provider: "claude",
        priority: "urgent",
        state: "closed",
        needs_attention: true,
        needs_attention_reason: GraderLoopProgress::NO_PROGRESS_REASON,
        needs_attention_since: Time.current
      )

      expect {
        described_class.ensure_repair_job!(repository)
      }.not_to change { repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count }
    end
  end

  describe ".recovered!" do
    before { repository.update!(ci_health: "healthy", grader_health: "healthy") }

    it "clears landing_paused on the repository" do
      repository.update!(landing_paused: true)
      described_class.recovered!(repository)
      expect(repository.reload.landing_paused).to be false
    end

    it "is idempotent when landing_paused is already false" do
      repository.update!(landing_paused: false)
      expect { described_class.recovered!(repository) }.not_to raise_error
      expect(repository.reload.landing_paused).to be false
    end

    # The policy is honored when choosing pause-vs-resume landing, and was
    # then ignored two lines later: the block was stamped onto every queued
    # workflow whenever main went broken, whatever the policy said.
    context "stamping queued workflows when main breaks" do
      def queued_workflow
        job = Factories.job_record(repository: repository, user: user, state: "queued")
        WorkUnits::Launcher.instantiate(kind: "initial", job: job)
      end

      it "does not block queued work under a policy that isolates unrelated failures" do
        repository.update!(risk_profile: "standard", ci_health: "broken")
        workflow = queued_workflow

        described_class.on_health_change!(repository)

        expect(repository.reload).not_to be_landing_paused
        expect(workflow.work_unit.reload.blocked_reason).to be_nil
        expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
      end

      # Whether main was red while a workflow ran is useful context even when
      # it gates nothing, so only the block is policy-dependent.
      it "still records that main was broken, which is context rather than a gate" do
        repository.update!(risk_profile: "standard", ci_health: "broken")
        workflow = queued_workflow

        described_class.on_health_change!(repository)

        expect(workflow.reload.artifact("main_broken")).to be(true)
      end

      it "blocks queued work under a strict policy that halts unrelated work" do
        repository.update!(risk_profile: "production", main_branch_repair_blocks_work: true, ci_health: "broken")
        workflow = queued_workflow

        described_class.on_health_change!(repository)

        expect(repository.reload).to be_landing_paused
        expect(workflow.work_unit.reload.blocked_reason).to eq("main_branch_health")
      end

      # A legitimate block still has to clear itself. Without a recheck this
      # waited on a later health transition, which never arrives while main
      # stays broken -- six workflows sat blocked for over seven days.
      it "schedules a recheck so even a legitimate block can clear itself" do
        repository.update!(risk_profile: "production", main_branch_repair_blocks_work: true, ci_health: "broken")
        workflow = queued_workflow
        allow(WorkflowPhaseAdmissionJob).to receive(:enqueue_once)

        described_class.on_health_change!(repository)

        expect(WorkflowPhaseAdmissionJob).to have_received(:enqueue_once)
          .with(workflow.id, hash_including(wait: StepDispatcher::START_BLOCKED_BACKOFF))
      end
    end

    context "unblocking queued workflows" do
      it "calls start_workflow for WorkUnit-blocked queued workflows with no runs" do
        job = Factories.job_record(repository: repository, state: "queued")
        blocked_workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
        blocked_workflow.work_unit.block!(reason: "main_branch_health", details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON })

        allow(WorkUnits::Launcher).to receive(:start!)
        described_class.recovered!(repository)
        expect(WorkUnits::Launcher).to have_received(:start!).with(blocked_workflow)
      end

      it "does not call start_workflow for queued workflows that already have runs" do
        Factories.job(repository: repository)
        # The job's workflow has a run on its first step — it was never blocked.

        allow(WorkUnits::Launcher).to receive(:start!)
        described_class.recovered!(repository)
        expect(WorkUnits::Launcher).not_to have_received(:start!)
      end

      it "does not call start_workflow for queued workflows on other repositories" do
        other_repo = Factories.repository(user: user)
        other_job = Factories.job_record(repository: other_repo, state: "queued")
        other_blocked = Workflow.create!(
          job: other_job,
          user: user,
          trigger_kind: "initial",
          agent_provider: "claude"
        )
        other_blocked.steps.create!(kind: "prepare", position: 0, iteration: 1)

        allow(WorkUnits::Launcher).to receive(:start!)
        described_class.recovered!(repository)
        expect(WorkUnits::Launcher).not_to have_received(:start!)
      end
    end

    context "retrying held jobs" do
      let(:held_job) { Factories.job(repository: repository) }
      let(:held_workflow) { held_job.latest_workflow }

      before do
        held_workflow.update_columns(state: "failed")
        held_workflow.set_artifact!("main_broken", true)
      end

      it "enqueues a retry for failed workflows with main_broken artifact" do
        allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
          RetryWorkflowEnqueuer::Result.new(workflow: held_workflow, error: nil, circuit: nil)
        )
        described_class.recovered!(repository)
        expect(RetryWorkflowEnqueuer).to have_received(:call).with(
          job: held_job,
          provider_validation: :none,
          automatic: true
        )
      end

      it "skips failed workflows without main_broken artifact" do
        held_workflow.update!(artifacts: {})

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        described_class.recovered!(repository)
      end

      it "skips failed workflows whose job is closed" do
        held_job.update_columns(state: "closed")

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        described_class.recovered!(repository)
      end

      it "skips stale failed workflows after a newer workflow has succeeded" do
        Workflow.create!(
          job: held_job,
          user: user,
          trigger_kind: "retry",
          agent_provider: "claude",
          state: "succeeded"
        )

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        described_class.recovered!(repository)
      end

      it "skips stale failed workflows while a newer workflow is active" do
        Workflow.create!(
          job: held_job,
          user: user,
          trigger_kind: "retry",
          agent_provider: "claude",
          state: "running"
        )

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        described_class.recovered!(repository)
      end

      it "skips stale failed workflows after any newer workflow exists" do
        Workflow.create!(
          job: held_job,
          user: user,
          trigger_kind: "retry",
          agent_provider: "claude",
          state: "failed"
        )

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        described_class.recovered!(repository)
      end

      it "skips failed workflows whose job has already been implemented" do
        held_job.update_columns(state: "implemented")

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        described_class.recovered!(repository)
      end

      it "attempts only the newest recoverable failed workflow per job" do
        newer_failed = Workflow.create!(
          job: held_job,
          user: user,
          trigger_kind: "retry",
          agent_provider: "claude",
          state: "failed"
        )
        newer_failed.set_artifact!("main_broken", true)

        allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
          RetryWorkflowEnqueuer::Result.new(workflow: newer_failed, error: nil, circuit: nil)
        )
        described_class.recovered!(repository)

        expect(RetryWorkflowEnqueuer).to have_received(:call).once.with(
          job: held_job,
          provider_validation: :none,
          automatic: true
        )
      end

      it "does not retry workflows for other repositories" do
        other_repo = Factories.repository(user: user)
        other_job = Factories.job(repository: other_repo)
        other_wf = other_job.latest_workflow
        other_wf.update_columns(state: "failed")
        other_wf.set_artifact!("main_broken", true)

        allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
          RetryWorkflowEnqueuer::Result.new(workflow: held_workflow, error: nil, circuit: nil)
        )
        described_class.recovered!(repository)

        # held_job (in repository) should be retried; other_job (in other_repo) should not
        expect(RetryWorkflowEnqueuer).to have_received(:call).with(job: held_job, provider_validation: :none, automatic: true)
        expect(RetryWorkflowEnqueuer).not_to have_received(:call).with(job: other_job, provider_validation: :none, automatic: true)
      end

      it "caps retries at MAX_RECOVERY_RETRIES" do
        (MainHealthChangedService::MAX_RECOVERY_RETRIES + 1).times do
          j = Factories.job_record(repository: repository)
          wf = Workflow.create!(
            job: j,
            user: user,
            trigger_kind: "initial",
            agent_provider: "claude",
            state: "failed"
          )
          wf.set_artifact!("main_broken", true)
        end
        # held_workflow + 11 more = 12 total; cap at 10

        allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
          RetryWorkflowEnqueuer::Result.new(workflow: held_workflow, error: nil, circuit: nil)
        )
        described_class.recovered!(repository)
        expect(RetryWorkflowEnqueuer).to have_received(:call).exactly(MainHealthChangedService::MAX_RECOVERY_RETRIES).times
      end

      it "only scans the most recent bounded set of failed workflows" do
        now = Time.current
        rows = Array.new(10_000) do |index|
          {
            job_id: held_job.id,
            user_id: user.id,
            trigger_kind: "retry",
            agent_provider: "claude",
            state: "failed",
            created_at: now + index.seconds,
            updated_at: now + index.seconds
          }
        end
        Workflow.insert_all!(rows)

        workflow_selects = []
        subscriber = lambda do |*, payload|
          sql = payload[:sql]
          workflow_selects << sql if sql.match?(/\ASELECT/i) && sql.include?("workflows")
        end

        expect(RetryWorkflowEnqueuer).not_to receive(:call)
        ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
          described_class.new(repository).send(:retry_held_jobs!)
        end

        expect(workflow_selects.size).to eq(2)
        expect(workflow_selects.first).to include("LIMIT")
        expect(workflow_selects.join("\n")).not_to match(/IN\s*\(\s*SELECT.+LIMIT/im)
      end

      it "looks up newer workflows in one grouped query instead of once per candidate" do
        20.times do
          job = Factories.job_record(repository: repository)
          workflow = Workflow.create!(
            job: job,
            user: user,
            trigger_kind: "initial",
            agent_provider: "claude",
            state: "failed"
          )
          workflow.set_artifact!("main_broken", true)
        end

        allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
          RetryWorkflowEnqueuer::Result.new(workflow: nil, error: "retry unavailable", circuit: nil)
        )
        workflow_selects = 0
        subscriber = lambda do |*, payload|
          sql = payload[:sql]
          workflow_selects += 1 if sql.match?(/\ASELECT/i) && sql.include?("workflows")
        end

        ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
          described_class.new(repository).send(:retry_held_jobs!)
        end

        expect(workflow_selects).to eq(4)
      end
    end

    context "rebasing PRs left with failing CI" do
      let(:started_launch_result) { instance_double(WorkUnits::Launcher::Result, started?: true) }
      let(:blocked_launch_result) { instance_double(WorkUnits::Launcher::Result, started?: false) }

      it "dispatches a mechanical rebase for an open Job with pr_checks_state == failing" do
        failing_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-failing",
          pr_number: 5,
          pr_checks_state: "failing"
        )

        rebase_workflow = instance_double(Workflow)
        allow(RebaseWorkflowSelector).to receive(:instantiate).and_return(rebase_workflow)
        allow(WorkUnits::Launcher).to receive(:start!).and_return(started_launch_result)

        described_class.recovered!(repository)

        expect(RebaseWorkflowSelector).to have_received(:instantiate).with(
          job: failing_job,
          artifacts: hash_including("repair_reason")
        )
        expect(WorkUnits::Launcher).to have_received(:start!).with(rebase_workflow)
      end

      # Regression: this sweep bypasses RebaseAttemptGuard on purpose, because
      # main recovering is new information worth another attempt. But it
      # bypassed the permanent block too, so a Job whose force_push refused to
      # publish a branch missing its latest handoff fix was re-dispatched on
      # every main-health flap -- a full rebase plus an agent run every few
      # minutes for two days, on a branch that could never be published,
      # because nothing about a moving base could supply the missing fix.
      it "does not rebase a Job whose last rebase failed non-retryably" do
        blocked_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-permanently-blocked",
          pr_number: 11,
          pr_checks_state: "failing"
        )
        allow(RebaseAttemptGuard).to receive(:permanently_blocked?).and_call_original
        allow(RebaseAttemptGuard).to receive(:permanently_blocked?).with(blocked_job).and_return(true)

        expect(RebaseWorkflowSelector).not_to receive(:instantiate)
        described_class.recovered!(repository)
      end

      # The bypass itself must survive: a Job merely cooling down, or capped on
      # transient failures, still gets its shot against the healthy base.
      it "still rebases a Job that is not permanently blocked" do
        retryable_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-retryable",
          pr_number: 12,
          pr_checks_state: "failing"
        )
        allow(RebaseAttemptGuard).to receive(:permanently_blocked?).and_call_original
        allow(RebaseAttemptGuard).to receive(:permanently_blocked?).with(retryable_job).and_return(false)

        rebase_workflow = instance_double(Workflow)
        allow(RebaseWorkflowSelector).to receive(:instantiate).and_return(rebase_workflow)
        allow(WorkUnits::Launcher).to receive(:start!).and_return(started_launch_result)

        described_class.recovered!(repository)

        expect(RebaseWorkflowSelector).to have_received(:instantiate).with(
          job: retryable_job,
          artifacts: hash_including("repair_reason")
        )
      end

      # Regression: main health flapping on one commit re-ran this sweep every
      # few minutes, and a Job already up to date with that commit got a no-op
      # rebase each time -- no push, so its checks never re-ran and it stayed
      # eligible for the next sweep.
      describe "a Job whose last rebase was already a no-op" do
        let(:main_sha) { "a" * 40 }
        let!(:noop_job) do
          Factories.job_record(
            repository: repository,
            state: "implemented",
            branch_name: "syrus/issue-noop",
            pr_number: 13,
            pr_checks_state: "failing"
          )
        end

        before do
          Workflow.create!(
            job: noop_job,
            user: user,
            trigger_kind: "rebase",
            agent_provider: "claude",
            state: "succeeded"
          ).set_artifact!("auto_rebase_result", {
            "succeeded" => true, "reason" => "rebased", "changed" => false,
            "pre_sha" => "b" * 40, "post_sha" => "b" * 40, "base_sha" => main_sha
          })
          allow(RebaseWorkflowSelector).to receive(:instantiate).and_return(instance_double(Workflow))
          allow(WorkUnits::Launcher).to receive(:start!).and_return(started_launch_result)
        end

        it "is not rebased again onto the same main commit" do
          repository.update!(last_health_checked_sha: main_sha)

          described_class.recovered!(repository)

          expect(RebaseWorkflowSelector).not_to have_received(:instantiate)
        end

        it "is rebased once main has moved past that commit" do
          repository.update!(last_health_checked_sha: "c" * 40)

          described_class.recovered!(repository)

          expect(RebaseWorkflowSelector).to have_received(:instantiate).with(
            job: noop_job,
            artifacts: hash_including("repair_reason")
          )
        end
      end

      it "does not rebase Jobs whose pr_checks_state is not failing" do
        Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-passing",
          pr_number: 6,
          pr_checks_state: "passing"
        )

        expect(RebaseWorkflowSelector).not_to receive(:instantiate)
        described_class.recovered!(repository)
      end

      it "does not rebase closed Jobs" do
        Factories.job_record(
          repository: repository,
          state: "closed",
          branch_name: "syrus/issue-closed",
          pr_number: 8,
          pr_checks_state: "failing"
        )

        expect(RebaseWorkflowSelector).not_to receive(:instantiate)
        described_class.recovered!(repository)
      end

      it "skips a Job that already has an active rebase" do
        Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-active-rebase",
          pr_number: 9,
          pr_checks_state: "failing"
        )
        allow(RebaseWorkflowSelector).to receive(:active_for_stack?).and_return(true)

        expect(RebaseWorkflowSelector).not_to receive(:instantiate)
        described_class.recovered!(repository)
      end

      it "skips a Job that already has an active merge train" do
        Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-active-train",
          pr_number: 10,
          pr_checks_state: "failing"
        )
        allow(RebaseWorkflowSelector).to receive(:active_merge_train_for_stack?).and_return(true)

        expect(RebaseWorkflowSelector).not_to receive(:instantiate)
        described_class.recovered!(repository)
      end

      it "caps the fan-out at MAX_RECOVERY_RETRIES" do
        (MainHealthChangedService::MAX_RECOVERY_RETRIES + 1).times do |i|
          Factories.job_record(
            repository: repository,
            state: "implemented",
            branch_name: "syrus/issue-failing-#{i}",
            pr_number: 100 + i,
            pr_checks_state: "failing"
          )
        end

        allow(RebaseWorkflowSelector).to receive(:instantiate).and_return(instance_double(Workflow))
        allow(WorkUnits::Launcher).to receive(:start!).and_return(started_launch_result)

        described_class.recovered!(repository)

        expect(RebaseWorkflowSelector).to have_received(:instantiate).exactly(MainHealthChangedService::MAX_RECOVERY_RETRIES).times
      end

      it "includes the rebased count in the recovery notification body" do
        Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-failing",
          pr_number: 5,
          pr_checks_state: "failing"
        )
        allow(RebaseWorkflowSelector).to receive(:instantiate).and_return(instance_double(Workflow))
        allow(WorkUnits::Launcher).to receive(:start!).and_return(started_launch_result)

        described_class.recovered!(repository)

        expect(Notification.last.body).to include("1 PR rebased")
      end

      it "does not count blocked launches toward the rebase count or fan-out cap" do
        (MainHealthChangedService::MAX_RECOVERY_RETRIES + 1).times do |i|
          Factories.job_record(
            repository: repository,
            state: "implemented",
            branch_name: "syrus/issue-blocked-#{i}",
            pr_number: 200 + i,
            pr_checks_state: "failing"
          )
        end
        allow(RebaseWorkflowSelector).to receive(:instantiate).and_return(instance_double(Workflow))
        allow(WorkUnits::Launcher).to receive(:start!).and_return(
          *Array.new(MainHealthChangedService::MAX_RECOVERY_RETRIES, blocked_launch_result),
          started_launch_result
        )

        described_class.recovered!(repository)

        expect(WorkUnits::Launcher).to have_received(:start!)
          .exactly(MainHealthChangedService::MAX_RECOVERY_RETRIES + 1).times
        expect(Notification.last.body).to include("1 PR rebased")
      end

      it "continues rebasing and emits the recovery notification after a lock conflict" do
        conflicting_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-conflicting",
          pr_number: 11,
          pr_checks_state: "failing"
        )
        remaining_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-remaining",
          pr_number: 12,
          pr_checks_state: "failing"
        )
        conflicting_workflow = instance_double(Workflow)
        remaining_workflow = instance_double(Workflow)
        conflict = Syrus::Host::WorkLauncher::LockConflict.new(
          lock_key: "job:#{conflicting_job.id}",
          work_unit: WorkUnit.new(id: -1)
        )

        allow(RebaseWorkflowSelector).to receive(:instantiate)
          .with(job: conflicting_job, artifacts: hash_including("repair_reason"))
          .and_return(conflicting_workflow)
        allow(RebaseWorkflowSelector).to receive(:instantiate)
          .with(job: remaining_job, artifacts: hash_including("repair_reason"))
          .and_return(remaining_workflow)
        allow(WorkUnits::Launcher).to receive(:start!).with(conflicting_workflow).and_raise(conflict)
        allow(WorkUnits::Launcher).to receive(:start!).with(remaining_workflow).and_return(started_launch_result)

        expect {
          described_class.recovered!(repository)
        }.to change { Notification.where(kind: "main_recovered").count }.by(1)

        expect(WorkUnits::Launcher).to have_received(:start!).with(remaining_workflow)
        expect(Notification.last.body).to include("1 PR rebased")
      end

      it "logs other dispatch failures and continues with remaining Jobs" do
        failing_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-dispatch-error",
          pr_number: 13,
          pr_checks_state: "failing"
        )
        remaining_job = Factories.job_record(
          repository: repository,
          state: "implemented",
          branch_name: "syrus/issue-after-error",
          pr_number: 14,
          pr_checks_state: "failing"
        )
        remaining_workflow = instance_double(Workflow)

        allow(RebaseWorkflowSelector).to receive(:instantiate)
          .with(job: failing_job, artifacts: hash_including("repair_reason"))
          .and_raise(StandardError, "dispatch failed")
        allow(RebaseWorkflowSelector).to receive(:instantiate)
          .with(job: remaining_job, artifacts: hash_including("repair_reason"))
          .and_return(remaining_workflow)
        allow(WorkUnits::Launcher).to receive(:start!).with(remaining_workflow).and_return(started_launch_result)
        allow(Rails.logger).to receive(:error)

        expect {
          described_class.recovered!(repository)
        }.to change { Notification.where(kind: "main_recovered").count }.by(1)

        expect(Rails.logger).to have_received(:error).with(
          include(repository.slug, failing_job.slug, "StandardError: dispatch failed")
        )
        expect(WorkUnits::Launcher).to have_received(:start!).with(remaining_workflow)
        expect(Notification.last.body).to include("1 PR rebased")
      end
    end

    context "recovery notification" do
      it "emits a main_recovered notification" do
        expect {
          described_class.recovered!(repository)
        }.to change { Notification.count }.by(1)

        notification = Notification.last
        expect(notification).to have_attributes(user: user, kind: "main_recovered")
        expect(notification.body).to include(repository.slug)
      end

      it "includes the retry count in the notification body when jobs were retried" do
        job = Factories.job(repository: repository)
        wf = job.latest_workflow
        wf.update_columns(state: "failed")
        wf.set_artifact!("main_broken", true)

        allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
          RetryWorkflowEnqueuer::Result.new(workflow: wf, error: nil, circuit: nil)
        )
        described_class.recovered!(repository)
        expect(Notification.last.body).to include("1 job")
      end

      it "omits the retry count from the notification body when no jobs were retried" do
        described_class.recovered!(repository)
        expect(Notification.last.body).not_to include("auto-retry")
      end

      it "does not emit a notification when the repository has no owner user" do
        repository.update_columns(user_id: nil)
        expect {
          described_class.recovered!(repository.reload)
        }.not_to change { Notification.count }
      end
    end
  end

  describe ".repair_landed!" do
    it "records the merged repair commit as healthy and resumes held work" do
      settle_main_health!(repository, sha: "broken123", ci_health: "broken", grader_health: "broken")
      repository.update!(landing_paused: true)
      allow(github_client).to receive(:branch_head_sha).and_return("fixed456")
      repair = repository.jobs.create!(
        user: user,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "landed repair",
        issue_body: "fixing main",
        agent_provider: "claude",
        priority: "high"
      )
      workflow = Workflow.create!(
        job: repair,
        user: user,
        trigger_kind: "auto_merge",
        agent_provider: "claude",
        state: "succeeded"
      )
      repair.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)

      described_class.repair_landed!(repository, job: repair)

      expect(repository.reload).to have_attributes(
        landing_paused: false,
        last_health_checked_sha: "fixed456",
        last_ci_evaluated_sha: "fixed456",
        last_graded_sha: "fixed456",
        ci_health: "healthy",
        grader_health: "healthy"
      )
      merged = MainBranchHealth::HealthCheck.where(repository: repository, sha: "fixed456", ci_health: "healthy", grader_health: "healthy")
      expect(merged).to exist
      expect(merged.count).to eq(1)
      expect(merged.first.workflow).to eq(workflow)
      expect(Notification.last).to have_attributes(user: user, kind: "main_recovered")
    end

    # Regression (plugins/main_branch_health/formal/MainBranchHealthModel/RepairLift.lean): the landed repair proves
    # only its own merge result healthy. A commit that reached main after it
    # was declared healthy without being graded, and the strict pause lifted.
    it "does not declare a later, ungraded main head healthy or lift the pause" do
      settle_main_health!(repository, sha: "broken123", ci_health: "broken", grader_health: "broken")
      repository.update!(landing_paused: true)
      allow(github_client).to receive(:branch_head_sha).and_return("later789")
      repair = repository.jobs.create!(
        user: user, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "landed repair", issue_body: "fixing main", agent_provider: "claude", priority: "high"
      )
      repair.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current, landed_sha: "fixed456")

      expect {
        described_class.repair_landed!(repository, job: repair)
      }.to have_enqueued_job(PollMainBranchHealthJob).with(repository.id)

      expect(repository.reload).to have_attributes(landing_paused: true, ci_health: "broken", grader_health: "broken")
      expect(MainBranchHealth::HealthCheck.where(repository: repository, sha: "later789", grader_health: "healthy")).not_to exist
    end

    it "declares the landed commit, not the repair branch's head, when main's head cannot be read" do
      settle_main_health!(repository, sha: "broken123", ci_health: "broken", grader_health: "broken")
      repository.update!(landing_paused: true)
      allow(github_client).to receive(:branch_head_sha).and_return(nil)
      repair = repository.jobs.create!(
        user: user, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "landed repair", issue_body: "fixing main", agent_provider: "claude", priority: "high"
      )
      workflow = Workflow.create!(job: repair, trigger_kind: "main_branch_repair", state: "succeeded", started_at: 10.minutes.ago)
      implement = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "succeeded")
      implement.runs.create!(job: repair, trigger_kind: "main_branch_repair", agent_provider: "claude",
        state: "succeeded", head_sha: "branch111")
      repair.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current, landed_sha: "fixed456")
      expect(repair.reload.head_sha).to eq("branch111")

      described_class.repair_landed!(repository, job: repair)

      expect(repository.reload).to have_attributes(last_graded_sha: "fixed456", grader_health: "healthy")
      expect(MainBranchHealth::HealthCheck.where(repository: repository, sha: "branch111")).not_to exist
    end

    it "keeps repositories without CI configured as no-CI healthy" do
      settle_main_health!(repository, sha: "broken123", ci_health: "not_configured", grader_health: "broken")
      allow(github_client).to receive(:branch_head_sha).and_return("fixed456")
      repair = repository.jobs.create!(
        user: user,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "landed repair",
        issue_body: "fixing main",
        agent_provider: "claude",
        priority: "high",
        state: "closed",
        closure_reason: "pr_merged"
      )

      described_class.repair_landed!(repository, job: repair)

      expect(repository.reload).to have_attributes(
        ci_health: "not_configured",
        grader_health: "healthy"
      )
      expect(repository.main_health).to eq("healthy")
    end
  end

  describe "#spawn_fix_job!" do
    it "reuses the concurrently created repair Job instead of raising when Job creation races on a duplicate slug" do
      # Simulates another process (e.g. a health poll racing an inline repair
      # check triggered from a concurrent Jobs#show request) already having
      # won the race and inserted the repair Job under the slug this call is
      # about to collide on.
      concurrent_job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
        state: "queued"
      )

      raised = false
      allow_any_instance_of(Job).to receive(:save!).and_wrap_original do |original, *args, **kwargs|
        instance = original.receiver
        if !raised && instance.system_kind == Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR
          raised = true
          raise ActiveRecord::RecordNotUnique, "Duplicate entry 'fix-broken-main-branch' for key 'jobs.index_jobs_on_slug'"
        else
          original.call(*args, **kwargs)
        end
      end

      result = nil
      expect {
        result = described_class.new(repository).send(:spawn_fix_job!)
      }.not_to raise_error

      expect(raised).to be true
      expect(result).to eq(concurrent_job)
      expect(repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR).count).to eq(1)
    end

    it "does not swallow a RecordNotUnique raised by a side effect after the Job itself was created" do
      # A RecordNotUnique from something deeper than the create! call (e.g.
      # WorkUnitLock creation inside advance_after_triage!, which has its own
      # independent unique-constraint handling) must never be misattributed
      # to the slug race this fix targets -- the rescue is scoped to just the
      # create! call for exactly this reason. It must propagate (and roll
      # back the whole atomic create+attach+advance transaction, the same
      # as any other error there), not be swallowed as "job already exists".
      allow_any_instance_of(Job).to receive(:advance_after_triage!).and_raise(
        ActiveRecord::RecordNotUnique, "Duplicate entry for key 'index_work_unit_locks_on_lock_key'"
      )

      expect {
        described_class.new(repository).send(:spawn_fix_job!)
      }.to raise_error(ActiveRecord::RecordNotUnique, /index_work_unit_locks_on_lock_key/)

      expect(repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR)).to be_empty
    end
  end

  def settle_main_health!(
    repository,
    sha: "abc123def456",
    ci_health: "broken",
    grader_health: "healthy",
    ci_failed_checks: [],
    grader_failed_names: nil,
    workflow: nil
  )
    repository.update!(
      last_health_checked_sha: sha,
      last_ci_evaluated_sha: sha,
      ci_health: ci_health,
      grader_health: grader_health
    )
    MainBranchHealth::HealthCheck.record_ci_poll(
      repository: repository,
      sha: sha,
      ci_health: ci_health,
      ci_failed_checks: ci_failed_checks
    )
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: repository,
      workflow: workflow,
      sha: sha,
      grader_health: grader_health,
      grader_failed_names: grader_failed_names
    )
    repository.reload
  end

  # Regression: main advanced (a fix was pushed) while a repair was still in
  # preflight on the previous commit. The repair kept grading the old snapshot
  # for an hour, reported failures main no longer had, and would have handed
  # an agent work that was already done.
  describe ".supersede_unneeded_preflight_repairs!" do
    def repair_job(state: "queued")
      repository.jobs.create!(
        user: user, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "repair", issue_body: "Main branch health is broken.", agent_provider: "claude",
        priority: "high", state: state
      )
    end

    def repair_workflow(job, implement_started: false)
      workflow = Workflow.create!(job: job, trigger_kind: "main_branch_repair", state: "running", started_at: 10.minutes.ago)
      Step.create!(workflow: workflow, kind: "preflight_grader_fanout", position: 0, state: "succeeded")
      implement = Step.create!(workflow: workflow, kind: "implement", position: 5, state: implement_started ? "running" : "queued")
      implement.runs.create!(job: job, trigger_kind: "main_branch_repair", agent_provider: "claude", state: "running") if implement_started
      workflow
    end

    # Production: a failed repair was retried, main turned healthy minutes
    # later when another repair landed, and the retry kept grading.
    it "closes a repair still in preflight once main is healthy" do
      repository.update!(main_branch_health_enabled: true, ci_health: "healthy", grader_health: "healthy")
      job = repair_job
      repair_workflow(job)

      described_class.supersede_unneeded_preflight_repairs!(repository)

      expect(job.reload).to have_attributes(state: "closed", closure_reason: "superseded")
    end

    it "keeps a repair that has started implementing" do
      repository.update!(main_branch_health_enabled: true, ci_health: "healthy", grader_health: "healthy")
      job = repair_job(state: "running")
      repair_workflow(job, implement_started: true)

      described_class.supersede_unneeded_preflight_repairs!(repository)

      expect(job.reload).not_to be_closed
    end

    it "runs when main health changes to healthy" do
      repository.update!(main_branch_health_enabled: true, ci_health: "healthy", grader_health: "healthy")
      job = repair_job
      repair_workflow(job)

      described_class.new(repository).on_health_change!

      expect(job.reload).to have_attributes(state: "closed", closure_reason: "superseded")
    end

    it "leaves a repair whose own preflight found main healthy to close itself" do
      repository.update!(main_branch_health_enabled: true, ci_health: "healthy", grader_health: "healthy")
      job = repair_job
      repair_workflow(job).set_artifact!("preflight_passed", true)

      described_class.supersede_unneeded_preflight_repairs!(repository)

      expect(job.reload).not_to be_closed
    end

    it "keeps repairs while main is still broken" do
      repository.update!(main_branch_health_enabled: true, ci_health: "broken", grader_health: "healthy")
      job = repair_job
      repair_workflow(job)

      described_class.supersede_unneeded_preflight_repairs!(repository)

      expect(job.reload).not_to be_closed
    end
  end

  describe ".supersede_stale_preflight_repairs!" do
    def repair_job(state: "queued")
      repository.jobs.create!(
        user: user, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "repair", issue_body: "Main branch health is broken.", agent_provider: "claude",
        priority: "high", state: state
      )
    end

    def repair_workflow(job, snapshot_sha:, implement_started: false)
      workflow = Workflow.create!(job: job, trigger_kind: "main_branch_repair", state: "running", started_at: 10.minutes.ago)
      fanout = Step.create!(workflow: workflow, kind: "preflight_grader_fanout", position: 0, state: "succeeded")
      implement = Step.create!(workflow: workflow, kind: "implement", position: 5, state: implement_started ? "running" : "queued")
      if implement_started
        implement.runs.create!(job: job, trigger_kind: "main_branch_repair", agent_provider: "claude", state: "running")
      end
      WorkflowSourceSnapshots.record!(workflow: workflow, creator_step: fanout, source_sha: snapshot_sha,
                                      source_ref: "refs/heads/main", tree_sha: "t" * 40)
      workflow
    end

    it "closes a repair still in preflight on a commit main has moved past" do
      job = repair_job
      repair_workflow(job, snapshot_sha: "a" * 40)

      described_class.supersede_stale_preflight_repairs!(repository, head_sha: "b" * 40)

      expect(job.reload).to have_attributes(state: "closed", closure_reason: "superseded")
    end

    it "keeps a repair whose preflight targets the current head" do
      job = repair_job
      repair_workflow(job, snapshot_sha: "b" * 40)

      described_class.supersede_stale_preflight_repairs!(repository, head_sha: "b" * 40)

      expect(job.reload).not_to be_closed
    end

    it "supersedes a stale preflight repair only once main is no longer broken" do
      job = repair_job
      repair_workflow(job, snapshot_sha: "a" * 40)
      repository.update_columns(main_branch_health_enabled: true, grader_health: "broken")

      described_class.supersede_stale_preflight_repairs!(repository.reload, head_sha: "b" * 40)

      expect(job.reload).not_to be_closed
    end

    it "keeps a repair that has already started implementing" do
      job = repair_job(state: "running")
      repair_workflow(job, snapshot_sha: "a" * 40, implement_started: true)

      described_class.supersede_stale_preflight_repairs!(repository, head_sha: "b" * 40)

      expect(job.reload).not_to be_closed
    end
  end
end

RSpec.describe "main branch repair creation concurrency", :ci_only do
  self.use_transactional_tests = false

  after do
    @repository&.destroy!
    complete_memory_offboarding!(@user) if @user
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "returns one live repair Job to concurrent callers for the same repository" do
    @user = Factories.user
    @repository = Factories.repository(
      user: @user,
      main_branch_health_enabled: true,
      main_branch_repair_enabled: true,
      main_branch_repair_blocks_work: true
    )
    @repository.update!(
      last_health_checked_sha: "concurrent123",
      ci_health: "broken",
      grader_health: "healthy"
    )

    arrivals = 0
    barrier_mutex = Mutex.new
    barrier = ConditionVariable.new
    services = 2.times.map { MainHealthChangedService.new(Repository.find(@repository.id)) }
    services.each do |service|
      allow(service).to receive(:blocking_fix_job).and_wrap_original do |original|
        barrier_mutex.synchronize do
          arrivals += 1
          barrier.broadcast
          barrier.wait(barrier_mutex, 0.2) if arrivals < services.size
        end
        original.call
      end
    end

    ready = Queue.new
    start = Queue.new
    errors = Queue.new
    results = Queue.new
    callers = services.map do |service|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          results << service.ensure_repair_job!(force: true)
        rescue StandardError => error
          errors << error
        end
      end
    end
    callers.size.times { ready.pop }
    callers.size.times { start << true }
    callers.each(&:join)
    raise errors.pop unless errors.empty?

    repair_jobs = @repository.jobs.where(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR)
    returned_jobs = callers.size.times.map { results.pop }
    expect(repair_jobs.count).to eq(1)
    expect(returned_jobs.map(&:id).uniq).to eq([ repair_jobs.pick(:id) ])
  end
end
