require "rails_helper"

RSpec.describe Jobs::LandedCommitsBackfill do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:logger) { ActiveSupport::Logger.new(nil) }
  let(:clone_path) { Pathname.new("/tmp/acme-widgets-bare") }
  let(:git) { GitRunner.new }
  let(:bare_clone) { RepositoryBareClone.new(repository, git:) }

  before do
    allow(bare_clone).to receive(:sync!)
    allow(bare_clone).to receive(:path).and_return(clone_path)
  end

  def landed_job(pr_number:, landed_sha:, issue_number: pr_number)
    Factories.job_record(
      user: user, repository: repository, issue_number: issue_number,
      state: "closed", closure_reason: "pr_merged",
      pr_number: pr_number, landed_sha: landed_sha, finished_at: Time.current
    )
  end

  def commit(sha:, message:)
    { sha:, commit: { message: } }
  end

  def service_for(commits_by_pr:, **opts)
    commits_by_pr.each do |number, commits|
      stub_request(:get, %r{\Ahttps://api\.github\.com/repos/#{Regexp.escape(repository.slug)}/pulls/#{number}/commits(?:\?|\z)})
        .to_return(status: commits == :not_found ? 404 : 200, body: commits.to_json, headers: { "Content-Type" => "application/json" })
    end
    described_class.new(repository:, git:, bare_clone:, logger:, **opts)
  end

  describe "regular Jobs" do
    it "records a multi-commit Job in original commit order" do
      job = landed_job(pr_number: 501, landed_sha: "mergedsha1")
      commits = [
        commit(sha: "orig1", message: "First"),
        commit(sha: "orig2", message: "Second"),
        commit(sha: "orig3", message: "Third")
      ]
      allow(git).to receive(:run)
        .with("log", "--first-parent", "--reverse", "-n", "3", "--pretty=format:%H", "mergedsha1", chdir: clone_path.to_s)
        .and_return("sha1\nsha2\nsha3\n")

      result = service_for(commits_by_pr: { 501 => commits }).call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(1)
      expect(result.commits_recorded).to eq(3)
      expect(result.skipped).to eq(0)
      expect(result.errors).to eq(0)

      rows = LandedCommit.where(landable: job).order(:position)
      expect(rows.pluck(:sha)).to eq(%w[sha1 sha2 sha3])
      expect(rows.pluck(:kind).uniq).to eq([ "implementation" ])
      expect(rows.pluck(:position)).to eq([ 0, 1, 2 ])
    end

    it "is idempotent: a second run skips a Job that already has LandedCommit rows" do
      job = landed_job(pr_number: 501, landed_sha: "mergedsha1")
      commits = [ commit(sha: "orig1", message: "First") ]
      allow(git).to receive(:run)
        .with("log", "--first-parent", "--reverse", "-n", "1", "--pretty=format:%H", "mergedsha1", chdir: clone_path.to_s)
        .and_return("sha1\n")

      service = service_for(commits_by_pr: { 501 => commits })
      service.call
      result = service.call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(0)
      expect(result.skipped).to eq(1)
      expect(LandedCommit.where(landable: job).pluck(:sha)).to eq([ "sha1" ])
    end

    it "logs and skips a Job when the GitHub API call fails, without aborting the run" do
      job = landed_job(pr_number: 501, landed_sha: "mergedsha1")
      commits = :not_found

      before_ids = LandedCommit.ids
      result = service_for(commits_by_pr: { 501 => commits }).call

      expect(result.checked).to eq(1)
      expect(result.errors).to eq(1)
      expect(result.failures.map(&:to_h)).to contain_exactly(
        hash_including(
          "repository_slug" => repository.slug,
          "landable_type" => "Job",
          "landable_id" => job.id,
          "landable_slug" => job.slug,
          "exception_class" => "Octokit::NotFound"
        )
      )
      expect(LandedCommit.ids).to match_array(before_ids)
    end
  end

  describe "merge-train landings" do
    def build_train(epic: nil, priority: nil)
      MergeTrain.create!(
        epic: epic, repository: repository, base_branch: "main",
        priority: priority, state: "succeeded",
        integration_branch: "syrus/merge-train-x", integration_sha: "mergesha",
        finished_at: Time.current
      )
    end

    def stub_two_parents(sha: "mergesha", base: "basesha", integration: "intsha")
      allow(git).to receive(:run)
        .with("log", "-1", "--pretty=format:%P", sha, chdir: clone_path.to_s)
        .and_return("#{base} #{integration}\n")
    end

    def stub_one_parent(sha: "mergesha", parent: "parentsha")
      allow(git).to receive(:run)
        .with("log", "-1", "--pretty=format:%P", sha, chdir: clone_path.to_s)
        .and_return("#{parent}\n")
    end

    def stub_ranged_log(entries, base: "basesha", integration: "intsha")
      body = entries.map { |sha, subject| "#{sha}\x1f#{subject}" }.join("\n")
      allow(git).to receive(:run)
        .with("log", "--reverse", "--pretty=format:%H%x1f%s", "#{base}..#{integration}", chdir: clone_path.to_s)
        .and_return(body)
    end

    def stub_first_parent_entries(entries, sha: "mergesha", count:)
      body = entries.map { |entry_sha, subject| "#{entry_sha}\x1f#{subject}" }.join("\n")
      allow(git).to receive(:run)
        .with("log", "--first-parent", "--reverse", "-n", count.to_s, "--pretty=format:%H%x1f%s", sha, chdir: clone_path.to_s)
        .and_return(body)
    end

    it "splits a 2+ member epic-backed train's commits per member with no cross-member bleed" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      job_b = landed_job(pr_number: 602, landed_sha: "mergesha", issue_number: 2)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)
      MergeTrainMember.create!(merge_train: train, job: job_b, position: 1)

      stub_two_parents
      stub_ranged_log([
        [ "shaA1", "Subject A1" ],
        [ "shaA2", "Subject A2" ],
        [ "shaB1", "Subject B1" ]
      ])
      commits_a = [
        commit(sha: "origA1", message: "Subject A1"),
        commit(sha: "origA2", message: "Subject A2")
      ]
      commits_b = [ commit(sha: "origB1", message: "Subject B1") ]

      result = service_for(commits_by_pr: { 601 => commits_a, 602 => commits_b }).call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(1)
      expect(result.commits_recorded).to eq(4) # 2 + 1 member commits + 1 integration merge
      expect(result.errors).to eq(0)

      a_rows = LandedCommit.where(landable: job_a).order(:position)
      expect(a_rows.pluck(:sha)).to eq(%w[shaA1 shaA2])
      expect(a_rows.pluck(:kind).uniq).to eq([ "implementation" ])

      b_rows = LandedCommit.where(landable: job_b).order(:position)
      expect(b_rows.pluck(:sha)).to eq(%w[shaB1])

      merge_row = LandedCommit.find_by(landable: epic, kind: "integration_merge")
      expect(merge_row.sha).to eq("mergesha")
      expect(LandedCommit.where(landable: epic, kind: "reconcile")).to be_empty
    end

    it "records a bundle-backed train's integration merge against the MergeTrain, not an Epic" do
      job_a = landed_job(pr_number: 701, landed_sha: "mergesha", issue_number: 1)
      train = build_train(priority: "medium")
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)

      stub_two_parents
      stub_ranged_log([ [ "shaA1", "Subject A1" ] ])
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]

      service_for(commits_by_pr: { 701 => commits_a }).call

      a_rows = LandedCommit.where(landable: job_a).order(:position)
      expect(a_rows.pluck(:sha)).to eq(%w[shaA1])

      merge_row = LandedCommit.find_by(kind: "integration_merge")
      expect(merge_row.landable).to eq(train)
      expect(merge_row.landable_type).to eq("MergeTrain")
    end

    it "records the leftover commit as a reconcile row when the range has more commits than the members" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)

      stub_two_parents
      stub_ranged_log([
        [ "shaA1", "Subject A1" ],
        [ "shaR1", "Reconcile subject" ]
      ])
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]

      result = service_for(commits_by_pr: { 601 => commits_a }).call

      expect(result.commits_recorded).to eq(3) # 1 member commit + 1 reconcile + 1 integration merge
      reconcile_row = LandedCommit.find_by(landable: epic, kind: "reconcile")
      expect(reconcile_row.sha).to eq("shaR1")
      expect(reconcile_row.position).to eq(0)
    end

    it "backfills a one-parent fast-forward train by matching member subjects in the first-parent tail" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      job_b = landed_job(pr_number: 602, landed_sha: "mergesha", issue_number: 2)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)
      MergeTrainMember.create!(merge_train: train, job: job_b, position: 1)

      stub_one_parent
      stub_first_parent_entries([
        [ "before", "Unrelated earlier commit" ],
        [ "shaA1", "Subject A1" ],
        [ "shaB1", "Subject B1" ]
      ], count: 502)
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]
      commits_b = [ commit(sha: "origB1", message: "Subject B1") ]

      result = service_for(commits_by_pr: { 601 => commits_a, 602 => commits_b }).call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(1)
      expect(result.commits_recorded).to eq(2)
      expect(result.errors).to eq(0)
      expect(LandedCommit.where(landable: job_a).pluck(:sha)).to eq([ "shaA1" ])
      expect(LandedCommit.where(landable: job_b).pluck(:sha)).to eq([ "shaB1" ])
      expect(LandedCommit.where(landable: epic)).to be_empty
    end

    it "records a trailing reconcile commit for a one-parent train without double-recording the integration SHA" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)

      stub_one_parent
      stub_first_parent_entries([
        [ "shaA1", "Subject A1" ],
        [ "mergesha", "Syrus merge-train reconciliation" ]
      ], count: 501)
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]

      result = service_for(commits_by_pr: { 601 => commits_a }).call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(1)
      expect(result.commits_recorded).to eq(2)
      expect(result.errors).to eq(0)
      expect(LandedCommit.where(landable: job_a).pluck(:sha)).to eq([ "shaA1" ])

      reconcile_row = LandedCommit.find_by(landable: epic, kind: "reconcile")
      expect(reconcile_row.sha).to eq("mergesha")
      expect(LandedCommit.where(landable: epic, kind: "integration_merge")).to be_empty
    end

    it "recovers a one-parent historical train when member subjects are outside the tiny tail" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      job_b = landed_job(pr_number: 602, landed_sha: "mergesha", issue_number: 2)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)
      MergeTrainMember.create!(merge_train: train, job: job_b, position: 1)

      stub_one_parent
      stub_first_parent_entries([
        [ "shaA1", "Subject A1" ],
        [ "shaB1", "Subject B1" ],
        [ "historical-extra-1", "Historical landing repair" ],
        [ "historical-extra-2", "Historical queue reconcile" ],
        [ "mergesha", "Syrus merge-train reconciliation" ]
      ], count: 502)
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]
      commits_b = [ commit(sha: "origB1", message: "Subject B1") ]

      result = service_for(commits_by_pr: { 601 => commits_a, 602 => commits_b }).call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(1)
      expect(result.errors).to eq(0)
      expect(result.commits_recorded).to eq(3)
      expect(LandedCommit.where(landable: job_a).pluck(:sha)).to eq([ "shaA1" ])
      expect(LandedCommit.where(landable: job_b).pluck(:sha)).to eq([ "shaB1" ])
      expect(LandedCommit.where(landable: epic, kind: "reconcile").pluck(:sha)).to eq([ "mergesha" ])
      expect(LandedCommit.where(sha: %w[historical-extra-1 historical-extra-2])).to be_empty
    end

    it "classifies an unmatched one-parent historical train as irrecoverable without writing rows" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)

      stub_one_parent
      stub_first_parent_entries([
        [ "other1", "Unrelated one" ],
        [ "other2", "Unrelated two" ]
      ], count: 501)
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]

      before_ids = LandedCommit.ids
      result = service_for(commits_by_pr: { 601 => commits_a }).call

      expect(result.recorded).to eq(0)
      expect(result.errors).to eq(1)
      expect(result.retryable_errors).to eq(0)
      expect(result.irrecoverable_errors).to eq(1)
      expect(result.failures.map(&:to_h)).to contain_exactly(
        hash_including(
          "repository_slug" => repository.slug,
          "landable_type" => "MergeTrain",
          "landable_id" => train.id,
          "exception_class" => "Jobs::LandedCommitsBackfill::IrrecoverableHistoryError",
          "retryable" => false
        )
      )
      expect(LandedCommit.ids).to match_array(before_ids)
    end

    it "is idempotent: a second run skips a train that already has LandedCommit rows" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)

      stub_two_parents
      stub_ranged_log([ [ "shaA1", "Subject A1" ] ])
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]

      service = service_for(commits_by_pr: { 601 => commits_a })
      service.call
      result = service.call

      expect(result.checked).to eq(1)
      expect(result.recorded).to eq(0)
      expect(result.skipped).to eq(1)
      expect(LandedCommit.where(landable: job_a).pluck(:sha)).to eq([ "shaA1" ])
      expect(LandedCommit.where(landable: epic).pluck(:sha)).to eq([ "mergesha" ])
    end

    it "fills missing member commits when an earlier run only recorded the integration merge" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      job_b = landed_job(pr_number: 602, landed_sha: "mergesha", issue_number: 2)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)
      MergeTrainMember.create!(merge_train: train, job: job_b, position: 1)
      LandedCommit.create!(landable: epic, sha: "mergesha", kind: "integration_merge", position: 0)

      stub_two_parents
      stub_ranged_log([
        [ "shaA1", "Subject A1" ],
        [ "shaB1", "Subject B1" ],
        [ "shaR1", "Syrus merge-train reconciliation" ]
      ])
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]
      commits_b = [ commit(sha: "origB1", message: "Subject B1") ]

      result = service_for(commits_by_pr: { 601 => commits_a, 602 => commits_b }).call

      expect(result.recorded).to eq(1)
      expect(result.commits_recorded).to eq(3)
      expect(LandedCommit.where(landable: job_a).pluck(:sha)).to eq([ "shaA1" ])
      expect(LandedCommit.where(landable: job_b).pluck(:sha)).to eq([ "shaB1" ])
      expect(LandedCommit.where(landable: epic, kind: "reconcile").pluck(:sha)).to eq([ "shaR1" ])
      expect(LandedCommit.where(sha: "mergesha").count).to eq(1)
    end

    it "rolls back the whole train (not just the failing member) when a later member's API call fails, so a resumed run makes progress" do
      epic = Factories.epic(user: user, repository: repository)
      job_a = landed_job(pr_number: 601, landed_sha: "mergesha", issue_number: 1)
      job_b = landed_job(pr_number: 602, landed_sha: "mergesha", issue_number: 2)
      train = build_train(epic: epic)
      MergeTrainMember.create!(merge_train: train, job: job_a, position: 0)
      MergeTrainMember.create!(merge_train: train, job: job_b, position: 1)

      stub_two_parents
      stub_ranged_log([
        [ "shaA1", "Subject A1" ],
        [ "shaB1", "Subject B1" ]
      ])
      commits_a = [ commit(sha: "origA1", message: "Subject A1") ]
      missing_pr = :not_found

      service = service_for(commits_by_pr: { 601 => commits_a, 602 => missing_pr })
      before_ids = LandedCommit.ids
      first_result = service.call

      expect(first_result.errors).to eq(1)
      expect(first_result.recorded).to eq(0)
      expect(first_result.failures.map(&:to_h)).to contain_exactly(
        hash_including(
          "repository_slug" => repository.slug,
          "landable_type" => "MergeTrain",
          "landable_id" => train.id,
          "exception_class" => "Octokit::NotFound"
        )
      )
      # Member A's subjects matched and would have been the first write in
      # the (rolled-back) transaction — assert nothing for the train
      # persisted, not just that B is missing.
      expect(LandedCommit.ids).to match_array(before_ids)

      commits_b = [ commit(sha: "origB1", message: "Subject B1") ]
      second_result = service_for(commits_by_pr: { 601 => commits_a, 602 => commits_b }).call

      expect(second_result.checked).to eq(1)
      expect(second_result.recorded).to eq(1)
      expect(second_result.errors).to eq(0)
      expect(LandedCommit.where(landable: job_a).count).to eq(1)
      expect(LandedCommit.where(landable: job_b).count).to eq(1)
      expect(LandedCommit.find_by(landable: epic, kind: "integration_merge")).to be_present
    end
  end

  it "supports dry runs without writing any LandedCommit rows" do
    landed_job(pr_number: 501, landed_sha: "mergedsha1")
    commits = [ commit(sha: "orig1", message: "First") ]
    allow(git).to receive(:run)
      .with("log", "--first-parent", "--reverse", "-n", "1", "--pretty=format:%H", "mergedsha1", chdir: clone_path.to_s)
      .and_return("sha1\n")

    before_ids = LandedCommit.ids
    result = service_for(commits_by_pr: { 501 => commits }).call(dry_run: true)

    expect(result.recorded).to eq(1)
    expect(result.commits_recorded).to eq(1)
    expect(LandedCommit.ids).to match_array(before_ids)
  end
end
