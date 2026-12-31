require "rails_helper"
require "ostruct"

RSpec.describe Steps::PromotionPublish do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:job) do
    Job.create!(
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: "Promote develop into main"
    )
  end
  # Launched as production launches it (PromotionDispatcher), so the Workflow
  # has the WorkUnit the merge lock is held on.
  let(:workflow) do
    WorkUnits::Launcher.instantiate(
      kind: "promotion",
      job: job,
      artifacts: { "promotion_source_branch" => "develop", "promotion_target_branch" => "main" }
    )
  end
  let(:step) { workflow.steps.find_by!(kind: "promotion_publish") }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: "promotion") }
  let(:handler) { described_class.new(run) }
  let(:branch_name) { "syrus/promote-develop-main-#{job.id}" }
  let(:workspace) do
    prepared_step_workspace(workflow, branch_name: branch_name, path: Pathname.new("/tmp/workspace"))
  end
  let(:git) { instance_double(GitRunner) }
  let(:client) { GithubClient.new(user: user, access_token: "ghp_test") }

  def stub_policy(mode:, approval_required: false)
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
      delivery:
        promotion:
          mode: #{mode}
          approval_required: #{approval_required}
    YAML
  end

  before do
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).and_return(client)
    allow(client).to receive(:access_token).and_return("token")
    allow(client).to receive(:open_pull_request_for_head).and_return(nil)
    allow(client).to receive(:pull_request).and_return(OpenStruct.new(state: "open", merged: false, merged_at: nil))
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://push.example/repo.git")
  end

  # NY41 (Lead L15): promotion writes to main, the branch every default-branch
  # landing lane merges into, so it holds main's merge lock while it does.
  describe "merge lock on the target branch" do
    let(:key) { "merge:repository:#{repository.id}" }

    before do
      stub_policy(mode: "direct")
      Steps::MergeLockControl.merge_lock_wait = 0
      Steps::MergeLockControl.merge_lock_poll = 0
    end

    after do
      Steps::MergeLockControl.merge_lock_wait = nil
      Steps::MergeLockControl.merge_lock_poll = nil
    end

    it "does not push while a landing holds main's merge lock" do
      holder_job = Factories.job_record(user: user, repository: repository, issue_number: 72)
      holder = WorkUnits::Launcher.instantiate(kind: "initial", job: holder_job).work_unit
      holder.work_unit_locks.create!(lock_key: key)
      allow(git).to receive(:run)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)
      expect(holder.work_unit_locks.active.where(lock_key: key)).to exist

      expect(git).not_to have_received(:run).with("push", anything, "HEAD:refs/heads/main", anything)
    end

    it "takes and releases main's merge lock around its push" do
      allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/main", chdir: "/tmp/workspace") do
        expect(WorkUnitLock.active.where(lock_key: key, work_unit: workflow.work_unit)).to exist
      end

      handler.call

      expect(WorkUnitLock.active.where(lock_key: key)).not_to exist
    end
  end

  describe "mode: direct" do
    before { stub_policy(mode: "direct") }

    it "pushes straight onto the target branch, records a promotion JobPrLink, and closes the job" do
      allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/main", chdir: "/tmp/workspace")

      handler.call

      expect(git).to have_received(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/main", chdir: "/tmp/workspace")
      link = job.pr_links.find_by!(role: JobPrLink::ROLE_PROMOTION)
      expect(link.source_ref).to eq("develop")
      expect(link.target_ref).to eq("main")
      expect(link.pr_number).to be_nil
      expect(link.metadata).to eq("pr_state" => "merged")
      apply_pending_job_closures!
      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("pr_merged")
    end

    it "raises StepFailed when the target branch moved since the promotion started" do
      allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/main", chdir: "/tmp/workspace")
        .and_raise(GitRunner::GitError.new(%w[push], 1, "! [rejected] HEAD -> main (fetch first)", kind: :push_rejected))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.cause).to have_attributes(kind: :push_rejected)
      end
      expect(job.pr_links.find_by(role: JobPrLink::ROLE_PROMOTION)).to be_nil
      expect(job.reload).not_to be_closed
    end
  end

  describe "mode: auto_pr" do
    before do
      allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/#{branch_name}", chdir: "/tmp/workspace")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/workspace").and_return("promotionsha123\n")
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:create_pull_request).and_return(OpenStruct.new(number: 501))
    end

    it "opens the PR and auto-merges it when operator approval is not required" do
      stub_policy(mode: "auto_pr", approval_required: false)
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

      handler.call

      expect(client).to have_received(:create_pull_request).with(
        repository.slug, base: "main", head: "#{repository.owner}:#{branch_name}",
        title: "Promote develop into main",
        body: a_string_including(PrProvenanceMarker.stamp(kind: "syrus_promotion", job: job))
      )
      expect(client).to have_received(:merge_pull_request).with(
        repository.slug, 501,
        commit_title: "Promote develop into main via Syrus",
        merge_method: "merge",
        sha: "promotionsha123"
      )
      link = job.pr_links.find_by!(role: JobPrLink::ROLE_PROMOTION)
      expect(link.pr_number).to eq(501)
      expect(link.metadata).to eq("pr_state" => "merged")
      apply_pending_job_closures!
      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("pr_merged")
    end

    it "opens the PR but leaves it for manual merge when operator approval is required" do
      stub_policy(mode: "auto_pr", approval_required: true)

      handler.call

      expect(client).to have_received(:create_pull_request)
      link = job.pr_links.find_by!(role: JobPrLink::ROLE_PROMOTION)
      expect(link.pr_number).to eq(501)
      expect(link.metadata).to eq("pr_state" => "open")
      expect(job.reload).not_to be_closed
    end

    it "reuses an already-recorded promotion PR instead of opening a duplicate" do
      stub_policy(mode: "auto_pr", approval_required: true)
      JobPrLink.record!(
        job: job, role: JobPrLink::ROLE_PROMOTION,
        source_repository_id: repository.id, source_ref: "develop",
        target_repository_id: repository.id, target_ref: "main",
        pr_number: 501, metadata: { "pr_state" => "open" }
      )

      handler.call

      expect(client).not_to have_received(:create_pull_request)
    end

    it "finishes a retry when GitHub already merged the recorded PR" do
      stub_policy(mode: "auto_pr", approval_required: false)
      JobPrLink.record!(
        job: job, role: JobPrLink::ROLE_PROMOTION,
        source_repository_id: repository.id, source_ref: "develop",
        target_repository_id: repository.id, target_ref: "main",
        pr_number: 501, metadata: { "pr_state" => "open" }
      )
      allow(client).to receive(:pull_request).with(repository.slug, 501, bypass_cache: true)
        .and_return(OpenStruct.new(state: "closed", merged: true, merged_at: Time.current))
      allow(client).to receive(:merge_pull_request)

      handler.call

      expect(git).not_to have_received(:run)
      expect(client).not_to have_received(:merge_pull_request)
      expect(job.pr_links.find_by!(role: JobPrLink::ROLE_PROMOTION).metadata).to eq("pr_state" => "merged")
      apply_pending_job_closures!
      expect(job.reload).to be_closed
    end

    it "opens a new PR when the recorded PR was closed without merging" do
      stub_policy(mode: "auto_pr", approval_required: false)
      JobPrLink.record!(
        job: job, role: JobPrLink::ROLE_PROMOTION,
        source_repository_id: repository.id, source_ref: "develop",
        target_repository_id: repository.id, target_ref: "main",
        pr_number: 400, metadata: { "pr_state" => "open" }
      )
      allow(client).to receive(:pull_request).with(repository.slug, 400, bypass_cache: true)
        .and_return(OpenStruct.new(state: "closed", merged: false, merged_at: nil))
      allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true))

      handler.call

      expect(client).to have_received(:create_pull_request)
      expect(client).to have_received(:merge_pull_request).with(repository.slug, 501, hash_including(sha: "promotionsha123"))
    end

    it "turns an integration-branch push rejection into a useful step failure" do
      stub_policy(mode: "auto_pr", approval_required: false)
      allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/#{branch_name}", chdir: "/tmp/workspace")
        .and_raise(GitRunner::GitError.new(%w[push], 1, "! [rejected] HEAD -> branch (fetch first)", kind: :push_rejected))

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.cause).to have_attributes(kind: :push_rejected)
      end
    end
  end

  describe "mode: manual_pr" do
    before do
      stub_policy(mode: "manual_pr", approval_required: false)
      allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/#{branch_name}", chdir: "/tmp/workspace")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/workspace").and_return("promotionsha123\n")
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:create_pull_request).and_return(OpenStruct.new(number: 777))
      allow(client).to receive(:merge_pull_request)
    end

    it "never auto-merges, even when operator approval is not required" do
      handler.call

      expect(client).not_to have_received(:merge_pull_request)
      link = job.pr_links.find_by!(role: JobPrLink::ROLE_PROMOTION)
      expect(link.metadata).to eq("pr_state" => "open")
      expect(job.reload).not_to be_closed
    end
  end
end
