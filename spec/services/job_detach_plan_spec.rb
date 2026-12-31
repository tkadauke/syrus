require "rails_helper"

RSpec.describe JobDetachPlan do
  let_it_be(:owner) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: owner, default_branch: "main") }
  let_it_be(:parent) do
    Factories.job_record(user: owner, repository: repository, branch_name: "syrus/parent", pr_number: 41)
  end
  let_it_be(:job) do
    Factories.job_record(
      user: owner, repository: repository, branch_name: "syrus/child", pr_number: 42, parent_job: parent
    )
  end
  let(:child_head) { "c" * 40 }
  let(:parent_head) { "p" * 40 }
  let(:owned_patch_base_sha) { "m" * 40 }

  it "computes the owned patch from the former parent head rather than the possibly stale PR base" do
    headers = { "Content-Type" => "application/json" }
    url = "https://api.github.com/repos/#{repository.slug}"
    stub_request(:get, "#{url}/pulls/42").to_return(headers: headers, body: { base: { ref: "stale-pr-base" } }.to_json)
    { job.branch_name => child_head, parent.branch_name => parent_head }.each do |branch, sha|
      stub_request(:get, "#{url}/git/refs/heads/#{branch}").to_return(headers: headers, body: { object: { sha: sha } }.to_json)
    end
    stub_repository_history(repository, base: parent_head, head: child_head, merge_base_sha: owned_patch_base_sha,
                            commits: [ { sha: child_head, message: "child change" } ])
    stub_repository_diff(repository, base: parent_head, head: child_head, files: [ { path: "child.rb", status: "modified", patch: "@@" } ])

    plan = described_class.for(job, destination_base: "main")

    expect(plan).to include(
      "commits_to_preserve" => [ { "sha" => child_head, "message" => "child change" } ],
      "patches_to_preserve" => [ { "path" => "child.rb", "status" => "modified", "patch" => "@@" } ],
      "live_pr_base" => "stale-pr-base", "former_parent_branch" => parent.branch_name,
      "former_parent_head" => parent_head, "owned_patch_base_sha" => owned_patch_base_sha,
      "current_branch_head" => child_head
    )
  end
end
