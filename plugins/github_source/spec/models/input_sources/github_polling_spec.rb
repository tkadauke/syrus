require "rails_helper"
require "ostruct"
require_relative "../../support/github_polling"

RSpec.describe InputSources::Github, :ci_only do
  include GithubPolling

  def poll(repository_to_poll = repository, **options)
    repository_to_poll.reload.github_input_source.poll!(**options)
  end

  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus", polling_enabled: true)
  end

  before do
    stub_no_workflow_judges
    stub_linked_prs
  end

  def issue(number: 42, labels: [ "syrus" ], body: "", state: "open", user_login: "reporter", updated_at: Time.current)
    OpenStruct.new(
      number: number,
      state: state,
      pull_request: nil,
      title: "Issue #{number}",
      body: body,
      updated_at: updated_at,
      user: OpenStruct.new(login: user_login),
      labels: labels.map { |name| Struct.new(:name, keyword_init: true).new(name: name) }
    )
  end

  # The recorded response predates the consolidated state=all scan.
  def stub_poll_fixture
    cassette = YAML.load_file(Rails.root.join("spec/cassettes/poll_repository_job/lists_issues.yml"))
    body = cassette.fetch("http_interactions").first.dig("response", "body", "string")
    stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(body: body, headers: { "Content-Type" => "application/json" })
  end

  def rate_limit_response(headers = {})
    { status: 403, body: { message: "API rate limit exceeded" }.to_json, headers: { "Content-Type" => "application/json" }.merge(headers) }
  end

  def expect_implementation(workflow, prepare:)
    kinds = workflow.steps.order(:position).pluck(:kind)
    expected = %w[implement dependency_audit summarize test_plan pr_open]
    expected.unshift("prepare") if prepare
    expect(kinds.first).to eq(expected.first)
    expect(kinds & %w[investigate submit_report]).to be_empty
    expect(kinds).not_to include("prepare") unless prepare
    expect(kinds.select { |kind| expected.include?(kind) }).to eq(expected)
  end

  def epic_marker(value)
    "<!-- syrus-epic: #{value} -->"
  end

  # Regression: duplicate Jobs for one issue. Polls of a repository are kept
  # apart only by limits_concurrency, whose semaphore expires (Solid Queue's
  # default period, three minutes); a longer poll can run beside the next,
  # and each read "no Job for this issue yet" at its start. Creating a Job
  # now re-checks for one under the repository row lock.
  describe "ingesting an issue another poll has just ingested" do
    it "dedupes against the Job created since this poll read its snapshot" do
      stub_issues([ issue(number: 77) ])
      stub_linked_prs { Fiber.yield(:snapshot) }
      polls = 2.times.map { Fiber.new { poll(force: true) } }
      expect(polls.map(&:resume)).to eq([ :snapshot, :snapshot ])

      jobs = Job.where(repository: repository, issue_number: 77)
      expect { polls.first.resume }.to change(jobs, :count).from(0).to(1)
      original = jobs.sole
      expect { polls.last.resume }.not_to change(jobs, :count)
      expect(polls.map(&:alive?)).to all(be(false))
      expect(jobs.reload.sole).to eq(original)
      expect(repository.reload.poll_issue_errors).to be_empty
    end
  end

  describe "#perform with per-issue controls" do
    it "creates an initial workflow whose first step is implement when the skip-prepare label is present" do
      stub_issues([ issue(labels: [ "syrus", Workflows::SKIP_PREPARE_LABEL ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      workflow = job.workflows.first
      expect(job).to be_skip_prepare
      expect_implementation(workflow, prepare: false)
    end

    it "recognizes hash-shaped skip-prepare labels" do
      github_issue = issue(labels: [])
      github_issue.labels = [
        { "name" => "syrus" },
        { name: Workflows::SKIP_PREPARE_LABEL }
      ]
      stub_issues([ github_issue ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      workflow = job.workflows.first
      expect_implementation(workflow, prepare: false)
    end

    # Filing an investigation used to be possible only by confirming a chat
    # proposal, which created a `direct` Job. An issue labelled for
    # investigation produced an ordinary implementation Job that was expected
    # to open a PR.
    it "files an issue carrying the investigation label as an investigation Job" do
      stub_issues([ issue(labels: [ "syrus", Workflows::INVESTIGATION_LABEL ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job).to be_investigation
      expect(job.kind).to eq("issue")

      job.advance_after_triage!
      workflow = job.workflows.first
      expect(workflow.trigger_kind).to eq("investigation")
      # investigate -> submit_report, and notably no pr_open: an investigation
      # produces a report, not a pull request.
      kinds = workflow.steps.order(:position).pluck(:kind)
      expect(kinds).not_to include("implement")
      expect(kinds).not_to include("pr_open")
      expect(kinds.select { |kind| %w[prepare investigate submit_report].include?(kind) }).to eq(%w[prepare investigate submit_report])
    end

    it "files an ordinary implementation Job when the investigation label is absent" do
      stub_issues([ issue(labels: [ "syrus" ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job).not_to be_investigation

      job.advance_after_triage!
      expect(job.workflows.first.trigger_kind).to eq("initial")
    end

    it "sets delivery_track from a syrus-track-<name> label on a new issue" do
      stub_issues([ issue(labels: [ "syrus", "syrus-track-hotfix" ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.delivery_track).to eq("hotfix")
    end

    it "leaves delivery_track nil when no track label is present" do
      stub_issues([ issue(labels: [ "syrus" ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.delivery_track).to be_nil
    end

    it "syncs delivery_track on re-poll when the issue's track label changes" do
      job = Factories.job(user: user, repository: repository, issue_number: 42, delivery_track: "hotfix")
      stub_issues([ issue(labels: [ "syrus" ]) ])

      poll

      expect(job.reload.delivery_track).to be_nil
    end

    it "keeps the initial workflow starting with prepare when the skip-prepare label is absent" do
      stub_issues([ issue(labels: [ "syrus" ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      workflow = job.workflows.first
      expect_implementation(workflow, prepare: true)
    end

    it "enqueues issue image ingestion when a new issue body embeds images" do
      stub_issues([ issue(body: "See ![screen](https://user-images.githubusercontent.com/1/screen.png)") ])

      expect { poll }.to have_enqueued_job(IngestIssueImagesJob).with { |id|
        expect(id).to eq(repository.jobs.find_by!(issue_number: 42).id)
      }
    end

    it "does not enqueue issue image ingestion when the issue body has no images" do
      stub_issues([ issue(body: "No screenshots here.") ])

      expect {
        poll
      }.not_to have_enqueued_job(IngestIssueImagesJob)
    end

    it "closes open issue jobs when GitHub reports the source issue closed" do
      job = Factories.job(user: user, repository: repository, issue_number: 720)
      run = job.runs.first
      closed_issue = issue(number: 720, state: "closed")
      stub_issues([ closed_issue ])

      poll

      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("issue_closed")
      expect(run.reload).to be_cancelled
    end

    it "leaves PR-backed jobs to the PR poller when their source issue is closed" do
      job = Factories.job(user: user, repository: repository, issue_number: 720, pr_number: 9, branch_name: "syrus/issue-720-1")
      closed_issue = issue(number: 720, state: "closed")
      stub_issues([ closed_issue ])

      poll

      expect(job.reload).to be_open
      expect(job.closure_reason).to be_nil
    end

    it "enqueues a ClassifyIssueJob for new classifier-pending jobs when the agent is configured" do
      user.update!(claude_oauth_token: "oat-test")
      stub_issues([ issue(number: 88, body: "Classify me, consul.") ])

      expect { poll }.to have_enqueued_job(ClassifyIssueJob).with { |id|
        expect(id).to eq(repository.jobs.find_by!(issue_number: 88).id)
      }
    end

    it "holds issues created by Syrus product owners before classifier triage" do
      Factories.user(role: "product_owner", github_handle: "pm")
      user.update!(claude_oauth_token: "oat-test")
      stub_issues([ issue(number: 89, user_login: "PM") ])

      expect {
        poll
      }.not_to have_enqueued_job(ClassifyIssueJob)

      job = Job.find_by!(repository: repository, issue_number: 89)
      expect(job).to be_needs_triage
      expect(job.workflows).to be_empty
    end

    it "ingests an Epic marker declaration as an Epic without creating a Job" do
      stub_issues([ issue(number: 77, body: epic_marker("Attachments rollout")) ])

      expect {
        poll
      }.to change(Epic, :count).by(1)
        .and change(Job, :count).by(0)

      epic = Epic.last
      expect(epic).to have_attributes(
        user: user,
        repository: repository,
        title: "Attachments rollout",
        github_issue_url: "https://github.com/acme/widgets/issues/77"
      )
    end

    it "does not treat a natural-language Epic line as routing metadata" do
      stub_issues([ issue(number: 77, body: "Epic: Attachments rollout") ])

      expect {
        poll
      }.to change(Job, :count).by(1)
        .and change(Epic, :count).by(0)

      job = Job.find_by!(repository: repository, issue_number: 77)
      expect(job.issue_body).to eq("Epic: Attachments rollout")
    end

    # An Epic tracking issue stays open and labeled after the Epic completes,
    # so the poller keeps seeing it. When the marker contract moved to an
    # explicit `<!-- syrus-epic -->` comment, every issue still using the old
    # leading `Epic:` line stopped parsing and was ingested as ordinary work:
    # an agent implemented the Epic's own summary as a task, on an Epic whose
    # children had already shipped. Recognizing the existing Epic record keeps
    # that idempotent without loosening the parser.
    it "does not ingest an issue already known as an Epic, even when its marker no longer parses" do
      Factories.epic(
        user: user,
        repository: repository,
        title: "Attachments rollout",
        github_issue_url: "https://github.com/#{repository.slug}/issues/77"
      )
      stub_issues([ issue(number: 77, body: "Epic: Attachments rollout") ])

      expect {
        poll
      }.to change(Job, :count).by(0)
        .and change(Epic, :count).by(0)
    end

    it "parses Epic Depends-on references while ingesting an Epic marker declaration" do
      prerequisite = Factories.epic(
        user: user,
        repository: repository,
        title: "Universal dashboard",
        github_issue_url: "https://github.com/acme/widgets/issues/534"
      )
      stub_issues([ issue(number: 535, body: "#{epic_marker("Workflows")}\n\nDepends-on: #534") ])

      poll

      epic = Epic.find_by!(github_issue_url: "https://github.com/acme/widgets/issues/535")
      expect(epic.depends_on_epics).to contain_exactly(prerequisite)
    end

    it "resolves pending Epic Depends-on references when the target Epic is ingested later" do
      dependent = issue(number: 535, body: "#{epic_marker("Workflows")}\n\nDepends-on: #534")
      prerequisite = issue(number: 534, body: epic_marker("Universal dashboard"))
      stub_issues([ dependent ])

      poll

      epic = Epic.find_by!(github_issue_url: "https://github.com/acme/widgets/issues/535")
      expect(epic.depends_on_epics).to be_empty
      expect(epic.pending_epic_dependency_refs).to contain_exactly(
        "owner" => "acme",
        "repo" => "widgets",
        "number" => 534,
        "github_issue_url" => "https://github.com/acme/widgets/issues/534"
      )

      stub_issues([ prerequisite ])
      poll

      prerequisite_epic = Epic.find_by!(github_issue_url: "https://github.com/acme/widgets/issues/534")
      expect(epic.reload.depends_on_epics).to contain_exactly(prerequisite_epic)
      expect(epic.pending_epic_dependency_refs).to eq([])
    end

    it "attaches a child issue to an already-ingested Epic and leaves triage for the Epic block" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/41",
        origin: "github_issue",
        state: "backlog"
      )
      stub_issues([ issue(number: 42, body: epic_marker("#41")) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to eq(epic)
      expect(job.state).to eq("blocked_by_epic")
      expect(job.triaging_reason).to eq("classifier_pending")
      expect(job.pending_epic_reference).to eq({})
      expect(job.runs).to be_empty
    end

    it "attaches a child issue with a bare same-repository Epic marker" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/41",
        origin: "github_issue",
        state: "backlog"
      )
      stub_issues([ issue(number: 42, body: epic_marker("41")) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to eq(epic)
      expect(job.state).to eq("blocked_by_epic")
      expect(job.pending_epic_reference).to eq({})
    end

    it "ingests GitHub-declared Epic children as one explicit dependency chain" do
      declaration = issue(number: 100, body: epic_marker("Widget hardening"))
      root = issue(number: 101, body: epic_marker("#100"))
      dependent = issue(number: 102, body: "#{epic_marker("#100")}\n\nDepends-on: #101")
      stub_issues([ declaration, root, dependent ])

      poll

      epic = Epic.find_by!(github_issue_url: "https://github.com/acme/widgets/issues/100")
      root_job = Job.find_by!(repository: repository, issue_number: 101)
      dependent_job = Job.find_by!(repository: repository, issue_number: 102)
      expect(epic.jobs).to contain_exactly(root_job, dependent_job)
      expect(dependent_job.depends_on_jobs).to contain_exactly(root_job)
      expect(repository.reload.poll_issue_errors).to eq([])
    end

    it "resolves an out-of-order GitHub child dependency into the same Epic chain" do
      declaration = issue(number: 100, body: epic_marker("Widget hardening"))
      dependent = issue(number: 102, body: "#{epic_marker("#100")}\n\nDepends-on: #101")
      root = issue(number: 101, body: epic_marker("#100"))
      stub_issues([ declaration, dependent, root ])

      poll

      root_job = Job.find_by!(repository: repository, issue_number: 101)
      dependent_job = Job.find_by!(repository: repository, issue_number: 102)
      expect(dependent_job.dependencies.sole).to have_attributes(
        depends_on_job: root_job,
        source: "parsed"
      )
      expect(repository.reload.poll_issue_errors).to eq([])
    end

    it "quarantines the out-of-order child whose pending dependency would branch the chain" do
      declaration = issue(number: 100, body: epic_marker("Widget hardening"))
      first_dependent = issue(number: 102, body: "#{epic_marker("#100")}\n\nDepends-on: #101")
      branching_dependent = issue(number: 103, body: "#{epic_marker("#100")}\n\nDepends-on: #101")
      root = issue(number: 101, body: epic_marker("#100"))
      stub_issues([ declaration, first_dependent, branching_dependent, root ])

      poll

      root_job = Job.find_by!(repository: repository, issue_number: 101)
      first_child = Job.find_by!(repository: repository, issue_number: 102)
      expect(first_child.depends_on_jobs).to contain_exactly(root_job)
      expect(Job.exists?(repository: repository, issue_number: 103)).to be(false)
      expect(repository.reload.poll_issue_errors).to contain_exactly(
        include(
          "issue_number" => 103,
          "error_class" => "ActiveRecord::RecordInvalid",
          "error_message" => include("Epic dependencies must form a single chain")
        )
      )
    end

    it "ignores the incompatible investigation label on an Epic child" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/41",
        origin: "github_issue",
        state: "in_progress"
      )
      child = issue(number: 42, body: epic_marker("#41"), labels: [ "syrus", Workflows::INVESTIGATION_LABEL ])
      stub_issues([ child ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.epic).to eq(epic)
      expect(job).not_to be_investigation
    end

    it "quarantines a disconnected GitHub child instead of starting a parallel Epic branch" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/41",
        origin: "github_issue",
        state: "in_progress"
      )
      first = issue(number: 42, body: epic_marker("#41"))
      second = issue(number: 43, body: epic_marker("#41"))
      stub_issues([ first, second ])

      poll

      first_job = Job.find_by!(repository: repository, issue_number: 42)
      expect(first_job.epic).to eq(epic)
      expect(first_job.runs).not_to be_empty
      expect(Job.exists?(repository: repository, issue_number: 43)).to be(false)
      expect(repository.reload.poll_issue_errors).to contain_exactly(
        include(
          "issue_number" => 43,
          "error_class" => "ActiveRecord::RecordInvalid",
          "error_message" => include("Add a Depends-on: line")
        )
      )
    end

    it "quarantines a GitHub child whose same-Epic dependency would branch the chain" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        github_issue_url: "https://github.com/acme/widgets/issues/41",
        origin: "github_issue",
        state: "in_progress"
      )
      root = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 42, state: "queued")
      existing_child = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 43, state: "queued")
      existing_child.dependencies.create!(depends_on_job: root, source: "manual")
      branching_child = issue(number: 44, body: "#{epic_marker("#41")}\n\nDepends-on: #42")
      stub_issues([ branching_child ])

      poll

      expect(Job.exists?(repository: repository, issue_number: 44)).to be(false)
      expect(repository.reload.poll_issue_errors).to contain_exactly(
        include(
          "issue_number" => 44,
          "error_class" => "ActiveRecord::RecordInvalid",
          "error_message" => include("Epic dependencies must form a single chain")
        )
      )
    end

    it "keeps a child issue in triaging with pending_epic_ref until the Epic is ingested" do
      child = issue(number: 42, body: epic_marker("#41"))
      declaration = issue(number: 41, body: epic_marker("Attachments rollout"))
      stub_issues([ child ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      expect(job.state).to eq("triaging")
      expect(job.triaging_reason).to eq("pending_epic_ref")
      expect(job.epic).to be_nil
      expect(job.pending_epic_reference).to eq(
        "owner" => "acme",
        "repo" => "widgets",
        "number" => 41,
        "github_issue_url" => "https://github.com/acme/widgets/issues/41",
        "origin" => "github_issue"
      )

      stub_issues([ declaration ])
      poll

      epic = Epic.find_by!(github_issue_url: "https://github.com/acme/widgets/issues/41")
      expect(job.reload.epic).to eq(epic)
      expect(job.state).to eq("blocked_by_epic")
      expect(job.triaging_reason).to eq("classifier_pending")
      expect(job.pending_epic_reference).to eq({})
      expect(job.runs).to be_empty
    end

    it "sets target_repository_id to the upstream when a fork repo's child issue references an upstream epic" do
      upstream = Factories.repository(user: user, owner: "acme", name: "core")
      fork = Factories.repository(user: user, owner: "acme", name: "core-fork", upstream_repository: upstream)
      epic = Factories.epic(
        user: user,
        repository: upstream,
        github_issue_url: "https://github.com/acme/core/issues/41",
        origin: "github_issue"
      )
      # Child issue on the fork must use owner/repo#number to resolve to the upstream epic.
      stub_issues([ issue(number: 42, body: epic_marker("acme/core#41")) ])

      poll(fork)

      job = Job.find_by!(repository: fork, issue_number: 42)
      expect(job.epic).to eq(epic)
      expect(job.target_repository_id).to eq(upstream.id)
      expect(job.effective_target_repository).to eq(upstream)
    end

    it "does not convert a pending Epic reference to an epicless Job on later polls" do
      stub_issues([ issue(number: 42, body: epic_marker("#41")) ])

      poll
      job = Job.find_by!(repository: repository, issue_number: 42)

      expect {
        poll
      }.not_to change { job.reload.attributes.slice("state", "triaging_reason", "epic_id", "pending_epic_reference") }
    end

    it "emits a system log entry when prepare is skipped" do
      stub_issues([ issue(labels: [ "syrus", Workflows::SKIP_PREPARE_LABEL ]) ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      run = job.runs.first
      expect(run.job_logs.pluck(:kind, :chunk)).to include([
        "system",
        "prepare skipped via '#{Workflows::SKIP_PREPARE_LABEL}' label"
      ])
    end

    it "quarantines a poison issue and continues ingesting the rest of the batch" do
      Factories.epic(repository: repository, origin: "github_issue", github_issue_url: "https://github.com/acme/widgets/issues/41")
      stub_issues([
        issue(number: 42, body: epic_marker("#41")),
        issue(number: 43, body: epic_marker("#41")),
        issue(number: 44)
      ])

      expect {
        poll
      }.to change(Job, :count).by(2)

      expect(Job.where(repository: repository).pluck(:issue_number)).to contain_exactly(42, 44)

      repository.reload
      expect(repository.last_poll_status).to eq("ok")
      expect(repository.last_poll_started_at).to be_present
      expect(repository.poll_issue_errors).to contain_exactly(
        include(
          "issue_number" => 43,
          "issue_title" => "Issue 43",
          "error_class" => "ActiveRecord::RecordInvalid",
          "error_message" => be_present
        )
      )
    end

    it "retries a quarantined issue on a later poll and clears its error after clean ingestion" do
      epic = Factories.epic(repository: repository, origin: "github_issue", github_issue_url: "https://github.com/acme/widgets/issues/41")
      Factories.job_record(repository: repository, epic: epic, issue_number: 42)
      stub_issues([ issue(number: 43, body: epic_marker("#41")) ])
      poll

      error = repository.reload.poll_issue_errors.sole
      expect(error).to include(
        "issue_number" => 43,
        "failure_count" => 1,
        "retry_exhausted" => false
      )

      stub_issues([])
      corrected = issue(number: 43, body: "#{epic_marker("#41")}\n\nDepends-on: #42")
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/43")
        .to_return(body: { number: 43, title: corrected.title, body: corrected.body, state: "open", labels: [ { name: "syrus" } ] }.to_json,
          headers: { "Content-Type" => "application/json" })
      travel_to(Time.iso8601(error.fetch("next_retry_at")) + 1.second) do
        expect { poll }.to change { Job.where(repository: repository, issue_number: 43).count }.from(0).to(1)
      end

      expect(repository.jobs.find_by!(issue_number: 43).epic).to eq(epic)
      expect(repository.reload.poll_issue_errors).to eq([])
    end

    it "keeps unresolved poll issue errors after a later clean poll" do
      repository.record_poll_issue_error!(issue_number: 43, issue_title: "Issue 43", error: ActiveRecord::RecordInvalid.new)
      previous = repository.reload.poll_issue_errors
      stub_issues([])

      poll

      expect(repository.reload.poll_issue_errors).to eq(previous)
      expect(previous.sole).to include("issue_number" => 43, "retry_exhausted" => false)
      expect(a_request(:get, "https://api.github.com/repos/acme/widgets/issues/43")).not_to have_been_made
    end

    it "leaves an exhausted quarantined issue visible without retrying it again" do
      Repository::POLL_ISSUE_RETRY_LIMIT.times do
        repository.record_poll_issue_error!(issue_number: 43, issue_title: "Issue 43", error: ActiveRecord::RecordInvalid.new)
      end
      previous = repository.reload.poll_issue_errors
      stub_issues([])

      poll

      expect(repository.reload.poll_issue_errors).to eq(previous)
      expect(previous.sole).to include("issue_number" => 43, "retry_exhausted" => true)
      expect(a_request(:get, "https://api.github.com/repos/acme/widgets/issues/43")).not_to have_been_made
    end

    it "leaves the watermark unchanged when a poll is killed before the batch is fully processed" do
      previous_watermark = 2.hours.ago
      repository.update!(last_poll_started_at: previous_watermark)
      stub_issues([ issue(number: 42, body: "![shot](https://user-images.githubusercontent.com/1/screen.png)"), issue(number: 43) ])
      interrupt = lambda do |*, payload|
        raise Interrupt if payload[:job].is_a?(IngestIssueImagesJob)
      end

      expect {
        ActiveSupport::Notifications.subscribed(interrupt, "enqueue.active_job") { poll }
      }.to raise_error(Interrupt)

      expect(repository.reload.last_poll_started_at.to_i).to eq(previous_watermark.to_i)
      expect(Job.where(repository: repository).pluck(:issue_number)).to contain_exactly(42)

      poll

      expect(Job.where(repository: repository).pluck(:issue_number)).to contain_exactly(42, 43)
      expect(repository.reload.last_poll_started_at).to be > previous_watermark
    end

    it "backs off instead of quarantining when a batched linked-PR lookup is rate-limited" do
      previous_watermark = 2.hours.ago
      repository.update!(last_poll_started_at: previous_watermark)
      stub_issues([ issue(number: 42), issue(number: 43) ])
      stub_request(:post, "https://api.github.com/graphql").to_return(rate_limit_response)

      expect {
        poll
      }.to have_enqueued_job(PollInputSourceJob).with(repository.github_input_source.id, force: false, transient_retry_attempt: 1)

      repository.reload
      expect(repository.last_poll_status).to eq("failed")
      expect(repository.last_poll_error).to include(Octokit::TooManyRequests.name)
      expect(repository.last_poll_started_at.to_i).to eq(previous_watermark.to_i)
      expect(repository.poll_issue_errors).to eq([])
      expect(Job.where(repository: repository).pluck(:issue_number)).to be_empty
    end

    it "parses Depends-on from the ingested issue body and waits to dispatch" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 41)
      prerequisite.close_with_reason!("cancelled")
      stub_issues([ issue(number: 42, body: "Depends-on: #41") ])

      expect {
        poll
      }.not_to have_enqueued_job(RunJob)

      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      expect(job.dependencies.first.depends_on_job).to eq(prerequisite)
      expect(job.runs).to be_empty
    end

    it "starts a dependency-waiting workflow once the dependency succeeds, without double-dispatching on a later poll" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 41)
      stub_issues([ issue(number: 42, body: "Depends-on: #41") ])

      poll
      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      expect(job.runs).to be_empty

      # Closing the prerequisite successfully now starts dependents eagerly
      # (Job#start_dependent_jobs_after_successful_close), rather than
      # waiting for a later poll.
      expect {
        prerequisite.close_with_reason!("pr_merged")
      }.to have_enqueued_job(RunJob)
      expect(job.reload.runs.count).to eq(1)

      expect {
        poll
      }.not_to have_enqueued_job(RunJob)
      expect(job.reload.runs.count).to eq(1)
    end

    it "promptly dispatches a landed-mode dependent after durable landing is recorded" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 41)
      stub_issues([ issue(number: 42) ])

      poll
      job = Job.find_by!(repository: repository, issue_number: 42)
      job.dependencies.create!(depends_on_job: prerequisite, source: "manual", satisfaction_mode: "landed")
      job.advance_after_triage!
      expect(job.runs).to be_empty

      prerequisite.update!(landed_sha: "a" * 40)
      expect {
        prerequisite.close_with_reason!("pr_merged")
      }.to have_enqueued_job(RunJob)

      expect(job.reload.runs.count).to eq(1)
    end

    it "records unresolved dependency references as pending and waits to dispatch" do
      stub_issues([ issue(number: 42, body: "Depends-on: #999") ])

      expect {
        poll
      }.not_to have_enqueued_job(RunJob)

      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!
      dependency = job.dependencies.first
      expect(job.runs).to be_empty
      expect(dependency).to be_pending
      expect(dependency.unresolved_slug).to eq("acme/widgets#999")
      expect(dependency).to have_attributes(
        depends_on_job: nil,
        unresolved_owner: "acme",
        unresolved_repo: "widgets",
        unresolved_number: 999
      )
    end

    it "starts a dangling dependency workflow once it appears and succeeds, without double-dispatching on a later poll" do
      stub_issues([ issue(number: 42, body: "Depends-on: #999") ])

      poll
      job = Job.find_by!(repository: repository, issue_number: 42)
      job.advance_after_triage!

      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 999)

      # Closing the prerequisite successfully now starts dependents eagerly
      # (Job#start_dependent_jobs_after_successful_close), rather than
      # waiting for a later poll.
      expect {
        prerequisite.close_with_reason!("pr_merged")
      }.to have_enqueued_job(RunJob)
      expect(job.reload.dependencies.first.depends_on_job).to eq(prerequisite)
      expect(job.runs.count).to eq(1)

      expect {
        poll
      }.not_to have_enqueued_job(RunJob)
      expect(job.runs.count).to eq(1)
    end
  end

  describe "untagged open issue count" do
    it "caches the count of open issues without the trigger or skip label, with a checked-at timestamp" do
      untagged_issues = [
        issue(number: 101, labels: []),
        issue(number: 102, labels: [ "bug" ])
      ]
      labeled_or_skipped_issues = [
        issue(number: 42, labels: [ "syrus" ]),
        issue(number: 43, labels: [ IngestPolicy::SKIP_LABEL ])
      ]
      allow_any_instance_of(Octokit::Client).to receive(:list_issues)
        .with(repository.slug, hash_including(state: "all"))
        .and_return(untagged_issues + labeled_or_skipped_issues)

      freeze_time do
        poll

        repository.reload
        expect(repository.untagged_open_issue_count).to eq(2)
        expect(repository.untagged_open_issues_checked_at).to eq(Time.current)
      end
    end

    it "marks the poll failed and retains cached data when the consolidated scan errors" do
      GithubSource::IssueCache.synchronize!(repository, [ issue(labels: []) ],
        linked_open_prs: {}, linked_lookup_numbers: {}, synced_at: 1.hour.ago, full_poll: false)
      cached = GithubSource::Issue.where(repository: repository).sole
      allow_any_instance_of(Octokit::Client).to receive(:list_issues)
        .and_raise(RuntimeError, "GitHub unavailable")

      expect {
        poll
      }.to raise_error(RuntimeError)

      repository.reload
      expect(repository.last_poll_status).to eq("failed")
      expect(GithubSource::Issue.where(repository: repository)).to contain_exactly(cached)
    end

    it "does not paginate all open issues again while the cached count is fresh" do
      repository.update!(untagged_open_issues_checked_at: 10.minutes.ago, untagged_open_issue_count: 12)
      scan = stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(body: "[]", headers: { "Content-Type" => "application/json" })

      poll

      expect(scan).to have_been_requested.once
      expect(repository.reload.untagged_open_issue_count).to eq(12)
    end

    it "skips the untagged-count call for an archived repository" do
      repository.archive!
      expect { poll }.not_to change { repository.reload.untagged_open_issues_checked_at }
      expect(a_request(:any, %r{https://api.github.com/})).not_to have_been_made
    end

    it "skips the untagged-count call when polling is disabled" do
      repository.update!(polling_enabled: false)
      expect { poll }.not_to change { repository.reload.untagged_open_issues_checked_at }
      expect(a_request(:any, %r{https://api.github.com/})).not_to have_been_made
    end
  end

  describe "GitHub issue cache synchronization" do
    it "populates, incrementally updates, and authoritatively reconciles cached issues idempotently" do
      opened = issue(number: 101, labels: [ "bug" ], updated_at: 2.hours.ago)
      stub_issues([ opened ])

      poll(force: true)
      poll(force: true)

      expect(GithubSource::Issue.where(repository: repository).count).to eq(1)
      expect(repository.reload.github_issues_synced_at).to be_present
      expect(repository.github_issues_full_synced_at).to be_present
      cached = GithubSource::Issue.where(repository: repository).find_by!(number: 101)
      expect(cached).to have_attributes(state: "open", labels: [ { "name" => "bug", "color" => "6b7280" } ])

      cursor = repository.reload.last_poll_started_at
      closed = issue(number: 101, state: "closed", labels: [ "done" ], updated_at: Time.current)
      allow_any_instance_of(Octokit::Client).to receive(:list_issues)
        .with(repository.slug, hash_including(state: "all", since: cursor.iso8601))
        .and_return([ closed ])

      poll
      expect(cached.reload).to have_attributes(state: "closed", labels: [ { "name" => "done", "color" => "6b7280" } ])

      stub_issues([])
      poll(force: true)
      expect(GithubSource::Issue.where(repository: repository)).to be_empty
    end

    it "preloads existing cache rows instead of querying once per scanned issue" do
      issues = (1..5).map { |number| issue(number: number, labels: [ "bug" ]) }
      sync = lambda do |batch|
        GithubSource::IssueCache.synchronize!(repository, batch,
          linked_open_prs: {}, linked_lookup_numbers: {}, synced_at: Time.current, full_poll: false)
      end
      sync.call(issues)
      reads = [ issues.take(1), issues ].map do |batch|
        selects = []
        subscriber = lambda do |*, payload|
          selects << payload[:sql] if payload[:sql].match?(/SELECT .*github_source_issues/i)
        end
        ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { sync.call(batch) }
        selects.size
      end

      expect(reads.last).to be <= reads.first
    end
  end

  describe "#perform", vcr: { cassette_name: "poll_repository_job/lists_issues" } do
    before do
      stub_poll_fixture
    end

    it "creates a Job for each issue that passes IngestPolicy and isn't dedup'd" do
      # Pre-seed: issue 46 already has a Job, must be dedup'd.
      Factories.job_record(user: user, repository: repository, issue_number: 46)

      expect {
        poll
      }.to change(Job, :count).by(1)

      created = Job.find_by!(repository: repository, issue_number: 42)
      expect(created.issue_number).to eq(42)
      expect(created.state).to eq("triaging")
      expect(created.runs).to be_empty
    end

    it "creates a Job whose workflow skips prepare when the issue has the prepare-skip label" do
      label = Struct.new(:name)
      issue = Struct.new(:number, :state, :pull_request, :labels).new(
        99,
        "open",
        nil,
        [
          label.new("syrus"),
          label.new(Job::PREPARE_SKIP_LABEL)
        ]
      )
      stub_issues([ issue ])

      poll

      job = Job.find_by!(repository: repository, issue_number: 99)
      job.advance_after_triage!
      workflow = job.latest_workflow
      expect_implementation(workflow, prepare: false)
      expect(workflow.artifact("prepare_skipped_reason")).to eq("issue_label")
    end

    it "dedups against any prior Job (open or closed) — prevents the duplicate-PR loop" do
      # Pre-seed: issue 46 has a Job whose initial run already succeeded
      # (PR is open and the thread is alive); issue 42 has a Job that
      # was closed. Either way the poller must not re-ingest. The old
      # code dedup'd only on active Job state and opened a fresh PR
      # every poll cycle.
      job_46 = Factories.job(user: user, repository: repository, issue_number: 46)
      job_46.runs.first.tap { |r| r.start!; r.succeed!; r.save! }

      job_42 = Factories.job_record(user: user, repository: repository, issue_number: 42)
      job_42.close_with_reason!("cancelled")

      expect {
        poll
      }.not_to change(Job, :count)
    end

    it "skips a non-existent or polling-disabled repository" do
      repository.update!(polling_enabled: false)
      expect {
        poll
      }.not_to change(Job, :count)
    end

    it "force: true polls even when polling_enabled is false" do
      repository.update!(polling_enabled: false)
      expect {
        poll(force: true)
      }.to change(Job, :count).by_at_least(1)
    end

    it "skips archived repositories even with force: true" do
      repository.archive!
      expect {
        poll(force: true)
      }.not_to change(Job, :count)
    end

    describe "preempted by external PR" do
      before do
        # Cassette returns issues #42 and #46. Pretend an external PR
        # already targets #42, but #46 is unspoken-for.
        stub_linked_prs(42 => 99)
      end

      it "creates a brand-new issue's Job in implemented state with the external PR captured, no Run" do
        expect {
          poll
        }.to change(Job, :count).by(2)  # one for #42 (preempted), one for #46 (normal)

        preempted = Job.find_by(repository: repository, issue_number: 42)
        expect(preempted.kind).to eq("issue")
        expect(preempted.state).to eq("implemented")
        expect(preempted.closure_reason).to be_nil
        expect(preempted.external_pr_number).to eq(99)
        expect(preempted.finished_at).to be_nil
        expect(preempted.runs).to be_empty   # no auto-Run

        normal = Job.find_by(repository: repository, issue_number: 46)
        expect(normal.state).to eq("triaging")
        expect(normal.runs).to be_empty
      end

      it "attaches the external PR to a stalled prior Job and marks it implemented" do
        # Pre-seed: #42 has a Job whose initial run failed and we never opened a PR.
        prior = Factories.job(user: user, repository: repository, issue_number: 42)
        prior.runs.first.tap { |r| r.fail!; r.save! }

        expect {
          poll
        }.to change { prior.reload.external_pr_number }.from(nil).to(99)

        expect(prior).to be_implemented
        expect(prior.closure_reason).to be_nil
        expect(prior.finished_at).to be_nil
      end

      it "attaches the external PR to a Job that already has a Syrus PR and leaves it reviewable" do
        prior = Factories.job_record(user: user, repository: repository, issue_number: 42, pr_number: 7, branch_name: "syrus/issue-42-1")
        # Job is open with a syrus PR; we just learned about a competing external PR.
        expect {
          poll
        }.to change { prior.reload.external_pr_number }.from(nil).to(99)

        expect(prior).to be_implemented
        expect(prior.closure_reason).to be_nil
      end

      it "cancels active Runs when an external PR makes an in-flight Job reviewable" do
        prior = Factories.job(user: user, repository: repository, issue_number: 42)
        run = prior.runs.first
        run.start!  # running

        poll
        prior.reload
        expect(prior.external_pr_number).to eq(99)
        expect(prior).to be_implemented
        expect(run.reload).to be_cancelled
      end

      it "does NOT record Syrus's own PR as external (closedByPullRequestsReferences includes ours)" do
        # Same setup as the "informational" test above, except now the
        # linked PR GitHub returns IS our own PR (#7). The detector must
        # recognize itself and skip the attachment instead of pretending
        # someone else opened the PR.
        prior = Factories.job_record(user: user, repository: repository, issue_number: 42, pr_number: 7, branch_name: "syrus/issue-42-1")
        # Override: GraphQL returns OUR PR as the linked one for #42.
        stub_linked_prs(42 => 7)

        poll
        expect(prior.reload.external_pr_number).to be_nil   # still nil — it's our own PR
      end

      # Regression: the poll reads its Jobs once, at the start. When the
      # Job's pr_open step publishes its PR while the poll is running, GitHub
      # already lists that PR as closing the issue, but the snapshot still
      # has no pr_number. Syrus took its own PR for an external one, which
      # (in the poller this replaced) closed an implemented Job as superseded
      # and stranded every Job that depended on it.
      it "does NOT record Syrus's own PR as external when the PR opened during the poll" do
        prior = Factories.job_record(user: user, repository: repository, issue_number: 42, branch_name: "syrus/issue-42-1")
        stub_linked_prs(42 => 7) { prior.update!(pr_number: 7) }

        expect {
          poll
        }.not_to change { prior.reload.state }

        expect(prior.external_pr_number).to be_nil
        expect(prior.closure_reason).to be_nil
      end
    end

    it "batches linked-PR checks once per poll, caps the issue count, and leaves overflow for a later poll" do
      repository.update!(untagged_open_issues_checked_at: 10.minutes.ago)
      github_issues = (1..60).map { |number| issue(number: number) }
      stub_issues(github_issues)

      batches = []
      stub_linked_prs { |numbers| batches << numbers }
      poll
      expect(batches).to contain_exactly(match_array((1..50).to_a))

      expect(Job.where(repository: repository).pluck(:issue_number)).to match_array((1..50).to_a)
      expect(repository.reload.last_poll_started_at).to be_nil
    end

    it "does not permanently miss external PR preemption for issues beyond the per-poll lookup budget" do
      repository.update!(untagged_open_issues_checked_at: 10.minutes.ago)
      github_issues = (1..60).map { |number| issue(number: number, updated_at: 5.minutes.ago) }
      stub_issues(github_issues)
      batches = []
      stub_linked_prs(51 => 99) { |numbers| batches << numbers }

      poll
      expect(batches).to contain_exactly(match_array((1..50).to_a))
      poll
      expect(batches.drop(1)).to contain_exactly(match_array((51..60).to_a))

      preempted = Job.find_by!(repository: repository, issue_number: 51)
      expect(preempted).to be_implemented
      expect(preempted.external_pr_number).to eq(99)
      expect(repository.reload.last_poll_started_at).to be_present
    end

    it "skips linked-PR checks for unchanged previously checked issues" do
      stale_issue = issue(number: 42, updated_at: 2.hours.ago)
      changed_issue = issue(number: 43, updated_at: Time.current)
      stale_job = Factories.job(user: user, repository: repository, issue_number: 42)
      changed_job = Factories.job(user: user, repository: repository, issue_number: 43)
      checked_at = 1.hour.ago.change(usec: 0)
      stale_job.update!(linked_open_pr_checked_at: checked_at)
      changed_job.update!(linked_open_pr_checked_at: checked_at)
      stub_issues([ stale_issue, changed_issue ])

      batches = []
      stub_linked_prs { |numbers| batches << numbers }
      poll
      expect(batches).to contain_exactly(match_array([ 43 ]))

      expect(stale_job.reload.linked_open_pr_checked_at).to eq(checked_at)
      expect(changed_job.reload.linked_open_pr_checked_at).to be >= repository.reload.last_poll_started_at
    end
  end

  describe "poll status tracking", vcr: { cassette_name: "poll_repository_job/lists_issues" } do
    before do
      stub_poll_fixture
    end

    it "sets last_poll_status to 'ok' and records last_poll_started_at after a successful poll" do
      freeze_time do
        poll
        repository.reload
        expect(repository.last_poll_status).to eq("ok")
        expect(repository.last_poll_started_at).to eq(Time.current)
        expect(repository.last_full_poll_at).to eq(Time.current)
        expect(repository.last_poll_error).to be_nil
      end
    end

    it "uses the previous poll start time for recurring incremental polls" do
      since = Time.zone.parse("2026-07-15 12:00:00 UTC")
      repository.update!(last_poll_started_at: since, last_full_poll_at: 1.hour.ago)
      stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(body: "[]", headers: { "Content-Type" => "application/json" })

      poll

      expect(a_request(:get, %r{/repos/acme/widgets/issues\?}).with(query: hash_including(state: "all", since: since.iso8601))).to have_been_made
    end

    it "does a full reconciliation poll when force is true" do
      since = Time.zone.parse("2026-07-15 12:00:00 UTC")
      repository.update!(last_poll_started_at: since, last_full_poll_at: 1.hour.ago)
      stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(body: "[]", headers: { "Content-Type" => "application/json" })

      poll(force: true)

      expect(a_request(:get, %r{/repos/acme/widgets/issues\?}).with(query: hash_including(state: "all"))).to have_been_made
      expect(a_request(:get, %r{/repos/acme/widgets/issues\?}).with(query: hash_including("since" => anything))).not_to have_been_made
      expect(repository.reload.last_full_poll_at).to eq(repository.last_poll_started_at)
      expect(repository.last_full_poll_at).to be > since
    end

    it "bounds the incremental polling blind spot with a periodic full reconciliation" do
      issue_labeled_during_gap = issue(number: 42, updated_at: 2.days.ago)
      cursor = 1.day.ago
      repository.update!(
        last_poll_started_at: cursor,
        last_full_poll_at: 1.hour.ago,
        untagged_open_issues_checked_at: Time.current
      )
      allow_any_instance_of(Octokit::Client).to receive(:list_issues) do |_client, _slug, state: "all", since: nil|
        next [] if state == "closed"

        since.present? && issue_labeled_during_gap.updated_at <= Time.iso8601(since) ? [] : [ issue_labeled_during_gap ]
      end

      expect {
        poll
      }.not_to change { Job.where(repository: repository, issue_number: 42).count }

      repository.update!(last_full_poll_at: 2.days.ago)

      expect {
        poll
      }.to change { Job.where(repository: repository, issue_number: 42).count }.from(0).to(1)
    end

    it "does not create duplicate Jobs during a periodic full reconciliation" do
      repository.update!(last_poll_started_at: 1.hour.ago, last_full_poll_at: 2.days.ago)
      existing = Factories.job(user: user, repository: repository, issue_number: 42)
      stub_issues([ issue(number: 42, updated_at: 3.days.ago) ])

      expect {
        poll
      }.not_to change { Job.where(repository: repository, issue_number: 42).count }

      expect(Job.where(repository: repository, issue_number: 42)).to contain_exactly(existing)
      expect(repository.reload.last_full_poll_at).to be_present
    end

    it "keeps the linked-PR lookup budget during a periodic full reconciliation" do
      previous_watermark = 1.hour.ago
      previous_full_poll = 2.days.ago
      repository.update!(
        last_poll_started_at: previous_watermark,
        last_full_poll_at: previous_full_poll,
        untagged_open_issues_checked_at: Time.current
      )
      github_issues = (1..60).map { |number| issue(number: number, updated_at: 3.days.ago) }
      allow_any_instance_of(Octokit::Client).to receive(:list_issues) do |_client, _slug, state: "all", since: nil|
        next [] if state == "closed"

        since.present? ? [] : github_issues
      end

      batches = []
      stub_linked_prs { |numbers| batches << numbers }
      poll
      expect(batches).to contain_exactly(match_array((1..50).to_a))

      expect(Job.where(repository: repository).pluck(:issue_number)).to match_array((1..50).to_a)
      repository.reload
      expect(repository.last_poll_started_at.to_i).to eq(previous_watermark.to_i)
      expect(repository.last_full_poll_at.to_i).to eq(previous_full_poll.to_i)
    end

    it "sets last_poll_status to 'failed' without advancing the watermark when GitHub raises" do
      previous_watermark = 2.hours.ago
      previous_full_poll = 3.hours.ago
      repository.update!(last_poll_started_at: previous_watermark, last_full_poll_at: previous_full_poll)
      error = RuntimeError.new("401 Bad credentials")
      allow_any_instance_of(Octokit::Client).to receive(:list_issues).and_raise(error)

      expect {
        poll
      }.to raise_error(RuntimeError)

      repository.reload
      expect(repository.last_poll_status).to eq("failed")
      expect(repository.last_poll_error).to eq(error.message)
      expect(repository.last_poll_started_at.to_i).to eq(previous_watermark.to_i)
      expect(repository.last_full_poll_at.to_i).to eq(previous_full_poll.to_i)
    end

    it "backs off autonomous polls when GitHub rate limits mid-poll without advancing the watermark" do
      previous_watermark = 2.hours.ago
      repository.update!(last_poll_started_at: previous_watermark)
      stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(rate_limit_response)

      expect {
        poll
      }.to have_enqueued_job(PollInputSourceJob).with(repository.github_input_source.id, force: false, transient_retry_attempt: 1)

      repository.reload
      expect(repository.last_poll_status).to eq("failed")
      expect(repository.last_poll_error).to include(Octokit::TooManyRequests.name)
      expect(repository.last_poll_started_at.to_i).to eq(previous_watermark.to_i)
    end

    it "does not re-enqueue sustained GitHub rate limits after the retry bound" do
      stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(rate_limit_response)

      expect {
        poll(transient_retry_attempt: described_class::MAX_TRANSIENT_GITHUB_RETRIES)
      }.not_to have_enqueued_job(PollInputSourceJob)

      repository.reload
      expect(repository.last_poll_status).to eq("failed")
      expect(repository.last_poll_error).to include(Octokit::TooManyRequests.name)
    end

    it "marks transient GitHub failures as failed while retrying" do
      error = Faraday::TimeoutError.new("execution expired")
      allow_any_instance_of(Octokit::Client).to receive(:list_issues).and_raise(error)

      expect {
        poll
      }.to have_enqueued_job(PollInputSourceJob).with(repository.github_input_source.id, force: false, transient_retry_attempt: 1)

      repository.reload
      expect(repository.last_poll_status).to eq("failed")
      expect(repository.last_poll_error).to include(error.message)
    end

    it "uses Retry-After headers when scheduling transient retries" do
      # The client records a 15-minute fallback reset when GitHub omits it.
      stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(rate_limit_response("retry-after" => "1200"))

      freeze_time do
        expect { poll }.to have_enqueued_job(PollInputSourceJob).at(20.minutes.from_now)
      end
    end

    it "does not schedule before Retry-After when reset headers are earlier" do
      freeze_time do
        stub_request(:get, %r{/repos/acme/widgets/issues\?}).to_return(
          rate_limit_response("retry-after" => "120", "x-ratelimit-reset" => 30.seconds.from_now.to_i.to_s)
        )
        expect { poll }.to have_enqueued_job(PollInputSourceJob).at(2.minutes.from_now)
      end
    end

    it "recovers after transient GitHub failures without operator intervention" do
      allow_any_instance_of(Octokit::Client).to receive(:list_issues).and_raise(Faraday::TimeoutError)

      expect {
        poll
      }.to have_enqueued_job(PollInputSourceJob).with(repository.github_input_source.id, force: false, transient_retry_attempt: 1)
      expect(repository.reload.last_poll_status).to eq("failed")

      expect {
        poll(transient_retry_attempt: 1)
      }.to have_enqueued_job(PollInputSourceJob).with(repository.github_input_source.id, force: false, transient_retry_attempt: 2)
      expect(repository.reload.last_poll_status).to eq("failed")

      stub_issues([])
      poll(transient_retry_attempt: 2)

      repository.reload
      expect(repository.last_poll_status).to eq("ok")
      expect(repository.last_poll_error).to be_nil
    end

    it "does not update poll status when the repository is archived (no poll ran)" do
      repository.archive!
      poll(force: true)
      repository.reload
      expect(repository.last_poll_status).to be_nil
    end

    it "does not update poll status when polling is disabled and force is false (no poll ran)" do
      repository.update!(polling_enabled: false)
      poll
      repository.reload
      expect(repository.last_poll_status).to be_nil
    end

    it "clears a prior failed status after a successful poll" do
      repository.update!(last_poll_status: "failed", last_poll_error: "old error")
      poll
      repository.reload
      expect(repository.last_poll_status).to eq("ok")
      expect(repository.last_poll_error).to be_nil
    end
  end
end
