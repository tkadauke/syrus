require "rails_helper"

RSpec.describe GitHistory::CommitAttributor do
  let_it_be(:repository) { Factories.repository }
  let(:viewer) { repository.user }

  def entry(sha:, subject: "a commit", author_name: "Ada Author", author_email: "ada@example.com",
            committer_name: "Cami Committer", committer_email: "cami@example.com", authored_at: "2026-08-01T00:00:00Z")
    {
      sha: sha, subject: subject, author_name: author_name, author_email: author_email,
      committer_name: committer_name, committer_email: committer_email, authored_at: authored_at
    }
  end

  subject(:attributor) { described_class.new(repository: repository, user: viewer) }

  it "classifies a raw commit with no matching Job as external_push, surfacing git author/committer info" do
    result = attributor.attribute(entry(sha: "a" * 40, subject: "direct push"))

    expect(result[:classification]).to eq("external_push")
    expect(result[:author]).to eq(name: "Ada Author", email: "ada@example.com")
    expect(result[:committer]).to eq(name: "Cami Committer", email: "cami@example.com")
    expect(result).not_to have_key(:job)
  end

  it "classifies a commit matching an external_pr Job's landed_sha as external_pr, not syrus_landed" do
    sha = "b" * 40
    job = Factories.job(
      user: viewer, repository: repository,
      kind: "external_pr", state: "implemented",
      issue_number: nil, external_pr_number: 77, external_pr_author: "octocat",
      landed_sha: sha
    )

    result = attributor.attribute(entry(sha: sha))

    expect(result[:classification]).to eq("external_pr")
    expect(result[:job]).to include(id: job.id)
    expect(result[:pr_number]).to eq(77)
    expect(result[:github_author]).to eq("octocat")
    expect(result[:pr_url]).to eq("https://github.com/#{repository.slug}/pull/77")
    expect(result[:author]).to eq(name: "Ada Author", email: "ada@example.com")
  end

  it "classifies a commit matching a non-external_pr Job's landed_sha as syrus_landed, attributing the creating user" do
    sha = "c" * 40
    job = Factories.job_record(repository: repository, user: viewer, kind: "issue", landed_sha: sha)

    result = attributor.attribute(entry(sha: sha))

    expect(result[:classification]).to eq("syrus_landed")
    expect(result[:job]).to include(id: job.id, slug: job.slug)
    expect(result[:user]).to eq(id: viewer.id, display_name: viewer.display_name)
  end

  describe "LandedCommit-based classification" do
    it "ignores matching LandedCommit rows belonging to another repository" do
      sha = "4" + "f" * 39
      other_repository = Factories.repository
      other_job = Factories.job_record(
        repository: other_repository, user: other_repository.user, kind: "issue"
      )
      local_job = Factories.job_record(repository: repository, user: viewer, kind: "issue")
      LandedCommit.create!(landable: other_job, sha: sha, kind: "implementation", position: 0)
      LandedCommit.create!(landable: local_job, sha: sha, kind: "implementation", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("syrus_landed")
      expect(result[:job]).to include(id: local_job.id, slug: local_job.slug)
    end

    it "deterministically prefers an implementation row over another row for the same repository and sha" do
      sha = "5" + "f" * 39
      epic = Factories.epic(repository: repository, user: viewer)
      job = Factories.job_record(repository: repository, user: viewer, kind: "issue", epic: epic)
      LandedCommit.create!(landable: epic, sha: sha, kind: "integration_merge", position: 0)
      LandedCommit.create!(landable: job, sha: sha, kind: "implementation", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("syrus_landed")
      expect(result[:job]).to include(id: job.id, slug: job.slug)
    end

    it "skips an orphaned LandedCommit row and continues to a valid candidate" do
      sha = "6" + "f" * 39
      orphaned_job = Factories.job_record(repository: repository, user: viewer, kind: "issue")
      local_job = Factories.job_record(repository: repository, user: viewer, kind: "issue")
      LandedCommit.create!(landable: orphaned_job, sha: sha, kind: "implementation", position: 0)
      orphaned_job.destroy!
      LandedCommit.create!(landable: local_job, sha: sha, kind: "implementation", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("syrus_landed")
      expect(result[:job]).to include(id: local_job.id, slug: local_job.slug)
    end

    it "classifies a commit with a LandedCommit(landable: Job, kind: implementation) row as syrus_landed" do
      sha = "5" + "a" * 39
      job = Factories.job_record(repository: repository, user: viewer, kind: "issue")
      LandedCommit.create!(landable: job, sha: sha, kind: "implementation", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("syrus_landed")
      expect(result[:job]).to include(id: job.id, slug: job.slug)
      expect(result[:user]).to eq(id: viewer.id, display_name: viewer.display_name)
    end

    it "classifies a merge-train member implementation row as the member Job" do
      sha = "8" + "d" * 39
      job = Factories.job_record(repository: repository, user: viewer, kind: "issue")
      train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                  integration_branch: "syrus/job-bundle-1")
      member = MergeTrainMember.create!(merge_train: train, job: job, position: 0)
      LandedCommit.create!(landable: member, sha: sha, kind: "implementation", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("syrus_landed")
      expect(result[:job]).to include(id: job.id, slug: job.slug)
      expect(result[:user]).to eq(id: viewer.id, display_name: viewer.display_name)
    end

    it "classifies a commit with a LandedCommit(landable: Epic, kind: integration_merge) row as epic_landed, returning ALL member jobs" do
      sha = "6" + "b" * 39
      epic = Factories.epic(repository: repository, user: viewer)
      job_one = Factories.job_record(repository: repository, user: viewer, kind: "issue", epic: epic, landed_sha: sha)
      job_two = Factories.job_record(repository: repository, user: viewer, kind: "issue", epic: epic, landed_sha: sha)
      LandedCommit.create!(landable: epic, sha: sha, kind: "integration_merge", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("epic_landed")
      expect(result[:epic]).to eq(id: epic.id, slug: epic.slug, title: epic.title)
      expect(result[:jobs]).to contain_exactly(
        hash_including(id: job_one.id, slug: job_one.slug),
        hash_including(id: job_two.id, slug: job_two.slug)
      )
    end

    it "classifies a commit with a LandedCommit(landable: Epic, kind: reconcile) row as epic_reconciliation, with no single Job" do
      sha = "7" + "c" * 39
      epic = Factories.epic(repository: repository, user: viewer)
      LandedCommit.create!(landable: epic, sha: sha, kind: "reconcile", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("epic_reconciliation")
      expect(result[:epic]).to eq(id: epic.id, slug: epic.slug, title: epic.title)
      expect(result).not_to have_key(:job)
      expect(result).not_to have_key(:jobs)
    end

    it "classifies a commit with a LandedCommit(landable: MergeTrain, kind: integration_merge) row as bundle_landed, returning ALL member jobs" do
      sha = "9" + "e" * 39
      job_one = Factories.job_record(repository: repository, user: viewer, kind: "issue", epic: nil, landed_sha: sha)
      job_two = Factories.job_record(repository: repository, user: viewer, kind: "issue", epic: nil, landed_sha: sha)
      train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                  integration_branch: "syrus/job-bundle-1")
      MergeTrainMember.create!(merge_train: train, job: job_one, position: 0)
      MergeTrainMember.create!(merge_train: train, job: job_two, position: 1)
      LandedCommit.create!(landable: train, sha: sha, kind: "integration_merge", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("bundle_landed")
      expect(result[:bundle]).to eq(id: train.id)
      expect(result[:jobs]).to contain_exactly(
        hash_including(id: job_one.id, slug: job_one.slug),
        hash_including(id: job_two.id, slug: job_two.slug)
      )
    end

    it "classifies a commit with a LandedCommit(landable: MergeTrain, kind: reconcile) row as bundle_reconciliation, with no single Job" do
      sha = "0" + "f" * 39
      train = MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                                  integration_branch: "syrus/job-bundle-2")
      LandedCommit.create!(landable: train, sha: sha, kind: "reconcile", position: 0)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("bundle_reconciliation")
      expect(result[:bundle]).to eq(id: train.id)
      expect(result).not_to have_key(:job)
      expect(result).not_to have_key(:jobs)
    end

    it "falls back to legacy Job#landed_sha matching when no LandedCommit row exists for the sha" do
      sha = "8" + "d" * 39
      job = Factories.job_record(repository: repository, user: viewer, kind: "issue", landed_sha: sha)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:classification]).to eq("syrus_landed")
      expect(result[:job]).to include(id: job.id, slug: job.slug)
      expect(result[:user]).to eq(id: viewer.id, display_name: viewer.display_name)
    end
  end

  it "attaches the Job's Epic when present" do
    sha = "d" * 40
    epic = Factories.epic(repository: repository, user: viewer)
    job = Factories.job_record(repository: repository, user: viewer, kind: "issue", landed_sha: sha, epic: epic)

    result = attributor.attribute(entry(sha: sha))

    expect(result[:epic]).to eq(id: epic.id, slug: epic.slug, title: epic.title)
  end

  it "omits the epic when the Job has none" do
    sha = "e" * 40
    Factories.job_record(repository: repository, user: viewer, kind: "issue", landed_sha: sha)

    result = attributor.attribute(entry(sha: sha))

    expect(result[:epic]).to be_nil
  end

  describe "origin resolution" do
    it "attributes origin to the GitHub issue via input_source_id" do
      sha = "f" * 40
      job = Factories.job_record(
        repository: repository, user: viewer, kind: "issue", landed_sha: sha,
        issue_number: 91, input_source: repository.github_input_source
      )

      result = attributor.attribute(entry(sha: sha))

      expect(result[:origin]).to eq(
        type: "github_issue",
        issue_number: 91,
        issue_url: "https://github.com/#{repository.slug}/issues/91"
      )
      expect(job.input_source_id).to eq(repository.github_input_source.id)
    end

    it "attributes origin to the cron ScheduledTasks::Task via scheduled_task_id" do
      sha = "1" + "a" * 39
      scheduled_task = ScheduledTasks::Task.create!(
        user: viewer, repository: repository,
        name: "Nightly sweep", prompt: "Do the thing",
        kind: "cron", cron_expression: "0 * * * *",
        minute_offset: 1, pr_pileup_policy: "skip"
      )
      job = Factories.job_record(
        repository: repository, user: viewer, kind: "cron", landed_sha: sha,
        issue_number: nil, scheduled_task_id: scheduled_task.id
      )

      result = attributor.attribute(entry(sha: sha))

      expect(result[:origin]).to eq(type: "cron", scheduled_task: { id: scheduled_task.id.to_s, name: "Nightly sweep" })
      expect(job.scheduled_task_id).to eq(scheduled_task.id)
    end

    it "attributes origin to chat and includes chat_session_id/title when the viewer can access the chat" do
      sha = "2" + "b" * 39
      job = Factories.job_record(repository: repository, user: viewer, kind: "direct", landed_sha: sha, issue_number: nil)
      chat_session = ChatSession.create!(user: viewer, repository: repository, title: "Ship the thing")
      chat_session.chat_attachments.create!(attachable: job)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:origin]).to eq(type: "chat", chat_session_id: chat_session.id, chat_title: "Ship the thing")
    end

    it "redacts chat_session_id and title when the viewer cannot access the originating chat" do
      other_user = Factories.user
      repository.repository_memberships.create!(user: other_user, role: "read")
      sha = "3" + "c" * 39
      job = Factories.job_record(repository: repository, user: other_user, kind: "direct", landed_sha: sha, issue_number: nil)
      chat_session = ChatSession.create!(user: other_user, repository: repository, title: "Private planning")
      chat_session.chat_attachments.create!(attachable: job)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:origin]).to eq(type: "chat")
      expect(result[:origin]).not_to have_key(:chat_session_id)
      expect(result[:origin]).not_to have_key(:chat_title)
    end

    it "falls back to unknown when the Job has no chat attachment, scheduled task, or input source" do
      sha = "4" + "d" * 39
      Factories.job_record(repository: repository, user: viewer, kind: "direct", landed_sha: sha, issue_number: nil)

      result = attributor.attribute(entry(sha: sha))

      expect(result[:origin]).to eq(type: "unknown")
    end
  end
end
