require "rails_helper"

# Remote branch deletion is destructive and must remain a deliberately small,
# reviewable surface. New cleanup paths go through BranchCleanup::Reconciler;
# this inventory also exposes older specialized lifecycle paths until they are
# migrated rather than allowing another direct deletion to appear unnoticed.
RSpec.describe "remote branch deletion" do
  OWNERSHIP_GATE_SITE = {
    "app/services/branch_cleanup/reconciler.rb" => [ "client.delete_branch(repository.slug, branch_name) ? result(:deleted, \"deleted\") : result(:failed, \"GitHub refused branch deletion\")" ]
  }.freeze

  SPECIALIZED_LIFECYCLE_SITES = {
    "app/jobs/grace_period_expiry_job.rb" => [ "client.delete_branch(job.repository.slug, job.branch_name)" ],
    "app/jobs/poll_pull_request_job.rb" => [ "fork_client.delete_branch(@job.repository.slug, @job.branch_name)" ],
    "app/services/credential_probe.rb" => [ 'client.delete_ref(repo_slug, "heads/#{branch}")' ],
    "app/services/github_client.rb" => [ "deleted = @client.delete_branch(repo_slug, branch_name)" ],
    "app/services/merge_train_failure_handler.rb" => [ "github_client.delete_branch(@workflow.job.repository.slug, branch)" ],
    "app/services/merge_train_member_landed_cleanup.rb" => [ "job.update_column(:branch_deleted_at, @now) if client.delete_branch(train.repository.slug, job.branch_name)" ],
    "app/services/reset_jobs/operation.rb" => [ "client.delete_branch(job.repository.slug, job.branch_name) if job.branch_name.present?" ],
    "app/services/steps/auto_merge.rb" => [ "job.update_column(:branch_deleted_at, Time.current) if client.delete_branch(repository.slug, job.branch_name)" ],
    "app/services/steps/merge_train_land.rb" => [ "client.delete_branch(repository.slug, branch_name)" ],
    "app/services/steps/pr_open.rb" => [ 'refspec = previous.present? ? "#{previous}:refs/heads/#{branch}" : ":refs/heads/#{branch}"' ],
    "plugins/coworkers/app/services/coworkers/remote_workspace.rb" => [
      '@git.run("push", authenticated_url, ":#{ref}", chdir: path)',
      '@git.run("push", authenticated_url, ":refs/heads/#{branch}", chdir: path)',
      '@git.run("push", "--force-with-lease=#{ref}:#{expected_sha}", authenticated_url, ":#{ref}", chdir: path)'
    ]
  }.freeze

  ALLOWED_SITES = SPECIALIZED_LIFECYCLE_SITES.merge(OWNERSHIP_GATE_SITE).freeze

  PATTERNS = [
    /\.delete_branch\(/,
    /\.delete_ref\([^,]+,\s*["']heads\//,
    /["']--delete["']\s*,(?!\s*["']refs\/tags\/)/,
    /["']:refs\/heads\//,
    /authenticated_url,\s*":#\{ref\}"/
  ].freeze

  it "recognizes push --delete branch arguments without inventorying tag cleanup" do
    branch_delete = '@git.run("push", url, "--delete", branch, chdir: path)'
    tag_delete = '@git.run("push", url, "--delete", "refs/tags/#{wip_tag}", chdir: path)'

    expect(PATTERNS).to include(satisfy { |pattern| branch_delete.match?(pattern) })
    expect(PATTERNS).not_to include(satisfy { |pattern| tag_delete.match?(pattern) })
  end

  it "keeps every core and plugin remote branch delete in the explicit inventory" do
    actual = Dir.glob(Rails.root.join("{app,plugins/*/{app,lib}}/**/*.rb")).each_with_object({}) do |file, sites|
      matches = File.readlines(file).filter_map do |line|
        line.strip if PATTERNS.any? { |pattern| line.match?(pattern) }
      end
      sites[Pathname(file).relative_path_from(Rails.root).to_s] = matches if matches.any?
    end

    expect(actual).to eq(ALLOWED_SITES), <<~MSG
      Remote branch deletion sites changed. Route new deletion through
      BranchCleanup::Reconciler and update this inventory only for an intentional
      ownership-gated or specialized lifecycle deletion.
    MSG
  end

  it "requires every GithubClient branch deleter to be listed by the BranchCleanup model" do
    actual = Dir.glob(Rails.root.join("{app,plugins/*/{app,lib}}/**/*.rb")).filter_map do |file|
      next unless File.read(file).match?(/\.delete_branch\(/)

      Pathname(file).relative_path_from(Rails.root).to_s
    end.sort

    expect(actual).to eq(BranchCleanup::Mirrors::FILES.sort), <<~MSG
      A remote branch deleter is outside the BranchCleanup formal model.
      Extend BranchCleanup.lean and its decision fixture before updating
      BranchCleanup::Mirrors::FILES.
    MSG
  end
end
