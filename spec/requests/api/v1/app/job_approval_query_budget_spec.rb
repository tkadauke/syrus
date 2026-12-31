require "rails_helper"

# Approving an Epic child runs Jobs::ApprovalCommand and the Epic rollup;
# approving the last child also launches the Epic's merge train, from the
# follow-up job the approval enqueues. Each Job reload on the way dropped the
# Job's loaded Repository and Epic, so later steps read them again, and a
# train launch read the Epic and its Repository again for every member.
RSpec.describe "App API Epic child approval reads", type: :request do
  let(:user) { Factories.user(admin: true) }

  before { sign_in_as(user) }

  def epic_with_children(count, implemented:, repository_name: "widgets")
    repository = Factories.repository(
      user: user, owner: "acme", name: repository_name,
      auto_merge_enabled: true, approval_propagates_to_github: false
    )
    epic = Factories.epic(user: user, repository: repository)
    epic.update_columns(state: "in_progress")
    children = Array.new(count) do |index|
      Factories.job_record(
        user: user, repository: repository, epic: epic,
        issue_number: 100 + index, state: index < implemented ? "implemented" : "approved",
        pr_number: 500 + index, branch_name: "syrus/issue-#{100 + index}",
        github_mergeable_state: "clean", mergeability_checked_at: Time.current
      )
    end
    [ epic, children ]
  end

  def approve(job)
    revision = job.reload.entity_revision
    metrics = capture_performance_budget do
      post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: revision }, as: :json
    end
    expect(response).to have_http_status(:ok)
    metrics
  end

  def repository_reads(metrics)
    metrics.fetch(:fingerprints).grep(/\ASELECT "repositories"\.\* FROM "repositories"/).size
  end

  def epic_reads(metrics)
    metrics.fetch(:fingerprints).grep(/\ASELECT "epics"\.\* FROM "epics" WHERE "epics"\."id" = \? LIMIT/).size
  end

  # Once to authorize the request, and once under the Job's row lock, where
  # auto-merge eligibility is judged on a fresh read.
  it "reads an Epic child's Repository twice while approving it" do
    _epic, children = epic_with_children(3, implemented: 3)

    metrics = approve(children.first)

    expect(children.first.reload).to be_approved
    expect(repository_reads(metrics)).to be <= 2,
      "approving an Epic child read its Repository #{repository_reads(metrics)} times"
  end

  it "answers the last child's approval before its merge train launches" do
    epic, children = epic_with_children(3, implemented: 1)

    approve(children.first)

    expect(response.parsed_body.dig("job", "state")).to eq("approved")
    expect(MergeTrain.where(epic: epic)).not_to exist
    expect(ApprovalFollowUpJob).to have_been_enqueued.with(children.first, user)
  end

  it "reads the Epic and its Repository no more often for a longer merge train" do
    reads = [ 2, 5 ].to_h do |size|
      epic, children = epic_with_children(size, implemented: 1, repository_name: "widgets-#{size}")
      approve(children.first)

      metrics = capture_performance_budget { perform_enqueued_jobs(only: ApprovalFollowUpJob) }

      expect(MergeTrain.find_by!(epic: epic).members.pluck(:job_id)).to match_array(children.map(&:id))
      [ size, { repository: repository_reads(metrics), epic: epic_reads(metrics) } ]
    end

    expect(reads.fetch(5)).to eq(reads.fetch(2)),
      "launching a merge train read the Epic and Repository per member: #{reads}"
  end
end
