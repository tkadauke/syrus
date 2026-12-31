require "rails_helper"

RSpec.describe CognitiveEngagementBackfillJob do
  let_it_be(:author) { Factories.user }

  before do
    commit = CognitiveEngagementEvents::HumanCommitSource::Commit.new(
      sha: "a" * 40, author_name: "Reviewer", author_email: author.email_address, authored_at: Time.current,
      files: [ CognitiveEngagementEvents::HumanCommitSource::FileChange.new(path: "example.rb", additions: 1, deletions: 0) ]
    )
    allow_any_instance_of(CognitiveEngagementEvents::HumanCommitSource).to receive(:each_commit).and_yield(commit)
  end

  def backfilled_repositories
    CognitiveEngagementEvent.where(user: author, source_type: "authored_line", path: "example.rb").pluck(:repository_id)
  end

  it "backfills a single requested repository" do
    repository = Factories.repository
    other_repository = Factories.repository

    described_class.perform_now(repository.id)

    expect(backfilled_repositories).to include(repository.id)
    expect(backfilled_repositories).not_to include(other_repository.id)
  end

  it "backfills all repositories when no repository is requested" do
    first = Factories.repository
    second = Factories.repository

    described_class.perform_now

    expect(backfilled_repositories).to include(first.id, second.id)
  end
end
