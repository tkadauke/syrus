require "rails_helper"
require "ostruct"
require_relative "../../support/github_polling"

RSpec.describe InputSources::Github do
  include GithubPolling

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
      source.config = { "trigger_label" => "delegate" }
      expect(source.trigger_label).to eq("delegate")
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
    before { stub_linked_prs }

    it "creates a Job for a new issue and sets external_ref and input_source" do
      stub_issues([ issue ])

      expect { source.poll! }.to change(Job, :count).by(1)

      job = Job.last
      expect(job.external_ref).to eq("42")
      expect(job.input_source).to eq(source)
      expect(job.issue_number).to eq(42)
    end

    it "creates an investigation Job from the investigation label" do
      stub_issues([ issue(labels: [ "syrus", Workflows::INVESTIGATION_LABEL ]) ])

      WorkflowActivity.synchronously { source.poll! }

      expect(Job.last).to be_investigation
    end

    it "sets the delivery track from a track label" do
      stub_issues([ issue(labels: [ "syrus", "syrus-track-hotfix" ]) ])

      source.poll!

      expect(Job.last.delivery_track).to eq("hotfix")
    end

    it "applies compatible label-derived attributes to Epic children" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue",
        title: "Batch epic",
        description: "Existing epic"
      )
      stub_issues([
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

    it "uses recovery-aware enqueueing for a classifier-pending issue" do
      user.update!(claude_oauth_token: "oat-test")
      stub_issues([ issue ])

      # A fresh issue has no prior queue failure, so a plain perform_later
      # would produce the same enqueue while bypassing blocker recovery.
      allow(ClassifyIssueJob).to receive(:enqueue_for_job!).and_call_original

      expect { source.poll! }.to have_enqueued_job(ClassifyIssueJob).with { |id|
        job = Job.find(id)
        expect(job).to have_attributes(repository: repository, issue_number: 42, triaging_reason: "classifier_pending")
        expect(job).to be_triaging
      }
      job = repository.jobs.find_by!(issue_number: 42)
      expect(ClassifyIssueJob).to have_received(:enqueue_for_job!).with(eq(job).or(eq(job.id)))
    end

    it "does not create a duplicate Job when the issue was already ingested" do
      stub_issues([ issue ])
      source.poll!
      original = repository.jobs.where(issue_number: 42).sole
      expect { source.poll! }.not_to change(Job, :count)
      expect(repository.jobs.where(issue_number: 42).sole).to eq(original)
    end

    it "creates exactly one Job when two plugin polls overlap" do
      stub_issues([ issue ])
      stub_linked_prs { Fiber.yield(:snapshot) }
      polls = 2.times.map { Fiber.new { source.poll!(force: true) } }

      expect(polls.map(&:resume)).to eq([ :snapshot, :snapshot ])
      polls.each(&:resume)
      expect(polls.map(&:alive?)).to all(be(false))

      expect(Job.where(repository: repository, issue_number: 42).count).to eq(1)
    end

    it "creates exactly one Epic-child Job when two plugin polls overlap" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue",
        title: "Batch epic",
        description: "Existing epic"
      )
      stub_issues([ issue(body: epic_marker("#77")) ])
      stub_linked_prs { Fiber.yield(:poll_snapshot) }
      # Resolving the parent Epic follows the child lookup. Let both polls
      # reach that point before either can attach a child.
      parent_loaded = lambda do |*, payload|
        Fiber.yield(:epic_child_snapshot) if payload[:class_name] == "Epic"
      end
      polls = 2.times.map { Fiber.new { source.poll!(force: true) } }

      expect(polls.map(&:resume)).to eq([ :poll_snapshot, :poll_snapshot ])
      ActiveSupport::Notifications.subscribed(parent_loaded, "instantiation.active_record") do
        expect(polls.map(&:resume)).to eq([ :epic_child_snapshot, :epic_child_snapshot ])
      end
      polls.each(&:resume)
      expect(polls.map(&:alive?)).to all(be(false))

      expect(Job.where(repository: repository, issue_number: 42).sole.epic).to eq(epic)
      expect(repository.reload.poll_issue_errors).to be_empty
    end

    it "closes open Jobs when their source issue is reported closed" do
      job = Factories.job(user: user, repository: repository, issue_number: 42)
      closed = issue(number: 42, state: "closed")
      stub_issues([ closed ])

      source.poll!

      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("issue_closed")
    end

    it "respects polling_enabled and skips disabled sources" do
      source.update!(polling_enabled: false)

      expect { source.poll! }.not_to change(Job, :count)
      expect(a_request(:any, %r{https://api.github.com/})).not_to have_been_made
    end

    it "returns without polling when the repository is archived" do
      repository.archive!

      expect { source.poll! }.not_to change(Job, :count)
      expect(a_request(:any, %r{https://api.github.com/})).not_to have_been_made
    end

    it "records poll status on the repository" do
      stub_issues([])

      source.poll!

      expect(repository.reload.last_poll_status).to eq("ok")
    end

    it "records poll failure on the repository when GitHub raises" do
      allow_any_instance_of(Octokit::Client).to receive(:list_issues).and_raise(Octokit::Error.new)

      expect { source.poll! }.to raise_error(Octokit::Error)
      expect(repository.reload.last_poll_status).to eq("failed")
    end

    it "ingests an Epic declaration without creating a Job" do
      stub_issues([ issue(number: 77, body: epic_marker("Attachments rollout")) ])

      expect { source.poll! }.to change(Epic, :count).by(1).and change(Job, :count).by(0)

      epic = Epic.last
      expect(epic.user).to eq(user)
      expect(epic.repository).to eq(repository)
      expect(epic.title).to eq("Attachments rollout")
    end

    it "does not route natural-language Epic lines" do
      stub_issues([ issue(number: 77, body: "Epic: Attachments rollout") ])

      expect { source.poll! }.to change(Job, :count).by(1).and change(Epic, :count).by(0)

      job = Job.find_by!(repository: repository, issue_number: 77)
      expect(job.input_source).to eq(source)
      expect(job.issue_body).to eq("Epic: Attachments rollout")
    end

    it "preloads prior jobs and referenced epics for the issue batch" do
      reads = [ 1, 5 ].map do |size|
        epic_number = 70 + size
        epic = Factories.epic(user: user, repository: repository, origin: "github_issue",
          github_issue_url: "https://github.com/acme/widgets/issues/#{epic_number}")
        existing = size.times.map { |i| Factories.job(repository: repository, issue_number: size * 100 + i) }
        new_number = size * 100 + size
        numbers = existing.map(&:issue_number) + [ new_number ]
        stub_issues(numbers.map { |number| issue(number: number, body: epic_marker("##{epic_number}")) })

        queries = capture_sql { source.poll!(force: true) }

        expect(repository.jobs.where(issue_number: numbers - [ new_number ])).to match_array(existing)
        expect(repository.jobs.where(issue_number: new_number).sole.epic).to eq(epic)
        queries.grep(/SELECT .*FROM [`"]?epics[`"]?.*github_issue_url/i).size
      end
      expect(reads.last).to be <= reads.first
    end

    it "ignores a marker targeting an operator-created Epic and records why" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/77"
      )
      stub_issues([ issue(body: epic_marker("#77")) ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to be_nil
      event = WorkflowActivityEvent.where(job: job, event_type: "epic_marker_ignored").sole
      expect(event.reason_key).to eq("epic_marker_ignored")
      expect(event.message).to include(epic.epic_marker_rejection(marker_origin: "github_issue", marker_user: user))
      expect(epic.origin).to eq("operator")
    end

    it "ignores a marker targeting another user's GitHub-origin Epic" do
      other_user = Factories.user
      epic = Factories.epic(
        user: other_user,
        repository: Factories.repository(user: other_user),
        title: "Other owner's Epic",
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "github_issue"
      )
      stub_issues([ issue(body: epic_marker("#77")) ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to be_nil
      event = WorkflowActivityEvent.where(job: job, event_type: "epic_marker_ignored").sole
      expect(event.reason_key).to eq("epic_marker_ignored")
      expect(event.message).to include(epic.epic_marker_rejection(marker_origin: "github_issue", marker_user: user))
    end

    it "ignores a marker targeting an Epic ingested from another source" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        title: "Imported elsewhere",
        github_issue_url: "https://github.com/acme/widgets/issues/77",
        origin: "linear_issue"
      )
      stub_issues([ issue(body: epic_marker("#77")) ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to be_nil
      event = WorkflowActivityEvent.where(job: job, event_type: "epic_marker_ignored").sole
      expect(event.reason_key).to eq("epic_marker_ignored")
      expect(event.message).to include(epic.epic_marker_rejection(marker_origin: "github_issue", marker_user: user))
    end

    it "sets external_ref and input_source on a preempted Job" do
      stub_linked_prs(42 => 9)
      stub_issues([ issue ])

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
