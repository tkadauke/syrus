require "rails_helper"
require "ostruct"

RSpec.describe InputSources::Github do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus", polling_enabled: true)
  end
  let(:source) { repository.github_input_source }

  def issue(number: 42, labels: [ "syrus" ], body: "", state: "open", user_login: "reporter")
    OpenStruct.new(
      number: number,
      state: state,
      pull_request: nil,
      title: "Issue #{number}",
      body: body,
      user: OpenStruct.new(login: user_login),
      labels: labels.map { |name| Struct.new(:name, keyword_init: true).new(name: name) }
    )
  end

  def epic_marker(value)
    "<!-- syrus-epic: #{value} -->"
  end

  describe "#trigger_label" do
    it "returns the config value" do
      expect(source.trigger_label).to eq("syrus")
    end

    it "falls back to 'syrus' when config is empty" do
      source.config = {}
      expect(source.trigger_label).to eq("syrus")
    end
  end

  describe "#dedup_key" do
    it "returns the issue number as a string" do
      iss = issue(number: 77)
      expect(source.dedup_key(iss)).to eq("77")
    end
  end

  describe "#poll!" do
    before do
      allow_any_instance_of(GithubClient).to receive(:linked_open_pr_for_issue).and_return(nil)
      allow_any_instance_of(GithubClient).to receive(:linked_open_prs_for_issues) do |client, slug, numbers|
        numbers.index_with { |number| client.linked_open_pr_for_issue(slug, number) }.compact
      end
      allow_any_instance_of(GithubClient).to receive(:list_all_issues) do |client, slug, state:, since: nil|
        issues = client.issues_with_label(slug, repository.trigger_label) +
          client.issues_with_label(slug, repository.trigger_label, state: "closed")
        issues.reverse.index_by(&:number).values.reverse
      end
    end

    it "creates a Job for a new issue and sets external_ref and input_source" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue ])

      expect { source.poll! }.to change(Job, :count).by(1)

      job = Job.last
      expect(job.external_ref).to eq("42")
      expect(job.input_source).to eq(source)
      expect(job.issue_number).to eq(42)
    end

    it "creates an investigation Job from the investigation label" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label)
        .and_return([ issue(labels: [ "syrus", Workflows::INVESTIGATION_LABEL ]) ])

      WorkflowActivity.synchronously { source.poll! }

      expect(Job.last).to be_investigation
    end

    it "sets the delivery track from a track label" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label)
        .and_return([ issue(labels: [ "syrus", "syrus-track-hotfix" ]) ])

      source.poll!

      expect(Job.last.delivery_track).to eq("hotfix")
    end

    it "applies compatible label-derived attributes to Epic children" do
      epic = Epic.create!(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue",
        title: "Batch epic",
        description: "Existing epic"
      )
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([
        issue(
          labels: [ "syrus", Workflows::INVESTIGATION_LABEL, "syrus-track-hotfix" ],
          body: epic_marker("#77")
        )
      ])

      source.poll!

      job = epic.jobs.sole
      expect(job).not_to be_investigation
      expect(job.delivery_track).to eq("hotfix")
    end

    it "enqueues classifier-pending issues through the recovery-aware classifier helper" do
      allow_any_instance_of(User).to receive(:agent_provider_configured?).and_return(true)
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue ])

      expect(ClassifyIssueJob).to receive(:enqueue_for_job!) do |created_job|
        expect(created_job).to be_a(Job)
        expect(created_job).to be_triaging
        expect(created_job.triaging_reason).to eq("classifier_pending")
      end

      source.poll!
    end

    it "does not create a duplicate Job when the issue was already ingested" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue ])
      source.poll!
      expect { source.poll! }.not_to change(Job, :count)
    end

    it "creates exactly one Job when two plugin polls overlap" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue ])
      allow_any_instance_of(described_class).to receive(:latest_jobs_by_issue_number).and_wrap_original do |original, *args|
        snapshot = original.call(*args)
        Fiber.yield(:snapshot)
        snapshot
      end
      polls = 2.times.map { Fiber.new { source.poll!(force: true) } }

      expect(polls.map(&:resume)).to eq([ :snapshot, :snapshot ])
      polls.each(&:resume)

      expect(Job.where(repository: repository, issue_number: 42).count).to eq(1)
    end

    it "creates exactly one Epic-child Job when two plugin polls overlap" do
      Epic.create!(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue",
        title: "Batch epic",
        description: "Existing epic"
      )
      allow_any_instance_of(GithubClient).to receive(:issues_with_label)
        .and_return([ issue(body: epic_marker("#77")) ])
      allow_any_instance_of(described_class).to receive(:latest_jobs_by_issue_number).and_wrap_original do |original, *args|
        snapshot = original.call(*args)
        Fiber.yield(:poll_snapshot)
        snapshot
      end
      allow_any_instance_of(described_class).to receive(:latest_job_for_issue).and_wrap_original do |original, *args|
        snapshot = original.call(*args)
        Fiber.yield(:epic_child_snapshot)
        snapshot
      end
      polls = 2.times.map { Fiber.new { source.poll!(force: true) } }

      expect(polls.map(&:resume)).to eq([ :poll_snapshot, :poll_snapshot ])
      expect(polls.map(&:resume)).to eq([ :epic_child_snapshot, :epic_child_snapshot ])
      polls.each(&:resume)

      expect(Job.where(repository: repository, issue_number: 42).count).to eq(1)
    end

    it "closes open Jobs when their source issue is reported closed" do
      job = Factories.job(user: user, repository: repository, issue_number: 42)
      closed = issue(number: 42, state: "closed")
      allow_any_instance_of(GithubClient).to receive(:issues_with_label) do |_client, _slug, _label, state: "open"|
        state == "closed" ? [ closed ] : []
      end

      source.poll!

      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("issue_closed")
    end

    it "respects polling_enabled and skips disabled sources" do
      source.update!(polling_enabled: false)

      expect(GithubClient).not_to receive(:for)
      expect { source.poll! }.not_to change(Job, :count)
    end

    it "returns without polling when the repository is archived" do
      repository.archive!

      expect(GithubClient).not_to receive(:for)
      expect { source.poll! }.not_to change(Job, :count)
    end

    it "records poll status on the repository" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([])

      source.poll!

      expect(repository.reload.last_poll_status).to eq("ok")
    end

    it "records poll failure on the repository when GitHub raises" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_raise(Octokit::Error.new)

      expect { source.poll! }.to raise_error(Octokit::Error)
      expect(repository.reload.last_poll_status).to eq("failed")
    end

    it "ingests an Epic declaration without creating a Job" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label)
        .and_return([ issue(number: 77, body: epic_marker("Attachments rollout")) ])

      expect { source.poll! }.to change(Epic, :count).by(1).and change(Job, :count).by(0)

      epic = Epic.last
      expect(epic.user).to eq(user)
      expect(epic.repository).to eq(repository)
      expect(epic.title).to eq("Attachments rollout")
    end

    it "does not route natural-language Epic lines" do
      allow_any_instance_of(GithubClient).to receive(:issues_with_label)
        .and_return([ issue(number: 77, body: "Epic: Attachments rollout") ])

      expect { source.poll! }.to change(Job, :count).by(1).and change(Epic, :count).by(0)

      job = Job.find_by!(repository: repository, issue_number: 77)
      expect(job.input_source).to eq(source)
      expect(job.issue_body).to eq("Epic: Attachments rollout")
    end

    it "preloads prior jobs and referenced epics for the issue batch" do
      epic = Epic.create!(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue",
        title: "Batch epic",
        description: "Existing epic"
      )
      existing = Factories.job(user: user, repository: repository, issue_number: 101)
      issues = [
        issue(number: 101, body: epic_marker("#77")),
        issue(number: 102, body: epic_marker("#77"))
      ]
      allow_any_instance_of(GithubClient).to receive(:issues_with_label) do |_client, _slug, _label, state: "open"|
        state == "closed" ? [] : issues
      end

      queries = capture_sql { source.poll! }

      expect(Job.where(issue_number: 101).sole).to eq(existing)
      expect(Job.where(issue_number: 102).sole.epic_id).to eq(epic.id)
      expect(queries.grep(/SELECT .*FROM [`"]?epics[`"]?.*github_issue_url/i).size).to be <= 1
      expect(queries.grep(/SELECT .*FROM [`"]?jobs[`"]?.*issue_number/i)).not_to be_empty
    end

    it "ignores a marker targeting an operator-created Epic and records why" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77"
      )
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue(body: epic_marker("#77")) ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to be_nil
      expect(WorkflowActivityEvent.where(job: job, event_type: "epic_marker_ignored").sole.message).to include("Epic marker ignored", "not created from a github issue")
      expect(epic.origin).to eq("operator")
    end

    it "ignores a marker targeting another user's GitHub-origin Epic" do
      other_user = Factories.user
      Epic.create!(
        user: other_user,
        repository: Factories.repository(user: other_user),
        title: "Other owner's Epic",
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue"
      )
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue(body: epic_marker("#77")) ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to be_nil
      expect(WorkflowActivityEvent.where(job: job, event_type: "epic_marker_ignored").sole.message).to include("belongs to another user")
    end

    it "ignores a marker targeting an Epic ingested from another source" do
      Epic.create!(
        user: user,
        repository: repository,
        title: "Imported elsewhere",
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "linear_issue"
      )
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue(body: epic_marker("#77")) ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to be_nil
      expect(WorkflowActivityEvent.where(job: job, event_type: "epic_marker_ignored").sole.message).to include("not created from a github issue")
    end

    it "sets external_ref and input_source on a preempted Job" do
      linked_pr = { number: 9 }
      allow_any_instance_of(GithubClient).to receive(:linked_open_pr_for_issue).and_return(linked_pr)
      allow_any_instance_of(GithubClient).to receive(:issues_with_label).and_return([ issue ])

      source.poll!

      job = Job.last
      expect(job).to be_implemented
      expect(job.external_ref).to eq("42")
      expect(job.input_source).to eq(source)
    end
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      queries << sql unless payload[:name] == "SCHEMA" || sql.include?("sqlite_master")
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
