require "rails_helper"
require_relative "../../support/linear_api"

RSpec.describe InputSources::Linear do
  include LinearApi

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:source) do
    InputSources::Linear.create!(
      repository: repository,
      user: user,
      polling_enabled: true,
      config: { "team_id" => "TEAM-123", "label_filter" => nil },
      credentials: { "api_key" => "lin_api_test" }
    )
  end

  def linear_issue(id: "abc-1", identifier: "LIN-1", title: "Fix bug", description: "Details", state_type: "started")
    {
      "id" => id,
      "identifier" => identifier,
      "title" => title,
      "description" => description,
      "state" => { "type" => state_type },
      "labels" => { "nodes" => [] }
    }
  end

  def epic_marker(value)
    "<!-- syrus-epic: #{value} -->"
  end

  describe "#config_schema" do
    it "returns team_id and label_filter field definitions" do
      schema = source.config_schema
      keys = schema.map { |f| f[:key] }
      expect(keys).to include("team_id", "label_filter")
    end

    it "marks team_id as required and label_filter as optional" do
      schema = source.config_schema
      team_id_field = schema.find { |f| f[:key] == "team_id" }
      label_filter_field = schema.find { |f| f[:key] == "label_filter" }
      expect(team_id_field[:required]).to be true
      expect(label_filter_field[:required]).to be false
    end
  end

  describe "#dedup_key" do
    it "returns the issue id string" do
      issue = linear_issue(id: "uuid-9999")
      expect(source.dedup_key(issue)).to eq("uuid-9999")
    end
  end

  describe "#label_filter" do
    it "returns nil when config has no label_filter" do
      expect(source.label_filter).to be_nil
    end

    it "returns the configured label filter when set" do
      source.config = source.config.merge("label_filter" => "syrus")
      expect(source.label_filter).to eq("syrus")
    end
  end

  describe "#validate_credentials!" do
    it "raises when api_key is blank" do
      source.credentials = { "api_key" => "" }
      expect { source.validate_credentials! }.to raise_error(RuntimeError)
    end

    it "preserves the cause when Linear rejects the credentials" do
      rejected = linear_request.to_return(status: 401)
      expect { source.validate_credentials! }.to raise_error(RuntimeError) { |error| expect(error.cause).to be_a(RuntimeError) }
      expect(rejected).to have_been_requested
    end

    it "raises when viewer returns nil (rate-limited)" do
      rejected = linear_request.to_return(status: 429)
      expect { source.validate_credentials! }.to raise_error(RuntimeError)
      expect(rejected).to have_been_requested
    end

    it "does not raise when viewer and teams return valid responses" do
      stub_linear_viewer
      stub_linear_teams([ { "id" => "TEAM-123", "name" => "Engineering" } ])
      expect { source.validate_credentials! }.not_to raise_error
    end

    it "raises when the configured team_id is not in the accessible teams list" do
      stub_linear_viewer
      teams = stub_linear_teams([ { "id" => "OTHER-TEAM", "name" => "Other" } ])
      expect { source.validate_credentials! }.to raise_error(RuntimeError)
      expect(teams).to have_been_requested
    end

    it "does not check teams when team_id is not configured" do
      source.config = source.config.merge("team_id" => "")
      stub_linear_viewer
      expect { source.validate_credentials! }.not_to raise_error
    end
  end

  describe "#poll!" do
    it "creates a Job for a new issue" do
      stub_linear_issues([ linear_issue ])

      expect { source.poll! }.to change(Job, :count).by(1)

      job = Job.last
      expect(job.issue_title).to eq("Fix bug")
      expect(job.issue_body).to eq("Details")
      expect(job.external_ref).to eq("abc-1")
      expect(job.input_source).to eq(source)
    end

    it "does not create a duplicate Job when already ingested" do
      stub_linear_issues([ linear_issue ])
      WorkflowActivity.synchronously { source.poll! }
      expect { source.poll! }.not_to change(Job, :count)
    end

    # Regression: the dedup check and the insert were not serialized, and
    # polls of one source overlap once the poll's concurrency semaphore
    # expires; jobs (input_source_id, external_ref) is not unique. A poll
    # whose check ran before another poll's insert created a second Job for
    # the same Linear issue.
    it "does not create a second Job when another poll ingested the issue after the check" do
      Factories.job_record(user: user, repository: repository, input_source: source, external_ref: "abc-1", state: "triaging")
      stub_linear_issues([ linear_issue ])
      allow(source).to receive(:existing_job_for_issue).and_return(nil)

      expect { source.poll! }.not_to change(Job, :count)
    end

    it "does not re-ingest a Linear issue after its prior Job closed" do
      Factories.job_record(
        user: user,
        repository: repository,
        input_source: source,
        external_ref: "abc-1",
        state: "closed"
      )
      stub_linear_issues([ linear_issue ])

      expect { source.poll! }.not_to change(Job, :count)
    end

    it "skips issues whose state type is cancelled" do
      cancelled = linear_issue(state_type: "cancelled")
      stub_linear_issues([ cancelled ])
      expect { source.poll! }.not_to change(Job, :count)
    end

    it "skips issues whose state type is completed" do
      completed = linear_issue(state_type: "completed")
      stub_linear_issues([ completed ])
      expect { source.poll! }.not_to change(Job, :count)
    end

    it "does nothing when polling_enabled is false" do
      source.update!(polling_enabled: false)
      expect { source.poll! }.not_to change(Job, :count)
    end

    it "records poll status ok on the repository after success" do
      stub_linear_issues([])
      source.poll!
      expect(repository.reload.last_poll_status).to eq("ok")
    end

    it "records poll failure on the repository when LinearClient raises" do
      linear_request.to_return(body: { errors: [ { message: "unauthorized" } ] }.to_json)
      expect { source.poll! }.to raise_error(RuntimeError)
      expect(repository.reload.last_poll_status).to eq("failed")
      expect(repository.reload.last_poll_error).to include("unauthorized")
    end

    it "quarantines a poison issue and continues ingesting later issues" do
      poison = linear_issue(id: "poison-id", identifier: "LIN-41", title: "Poison")
      valid = linear_issue(id: "valid-id", identifier: "LIN-42", title: "Valid")
      stub_linear_issues([ poison, valid ])
      allow(Job).to receive(:create!).and_wrap_original do |original, attrs|
        if attrs[:external_ref] == "poison-id"
          invalid = Job.new(attrs)
          invalid.errors.add(:base, "invalid Linear issue")
          raise ActiveRecord::RecordInvalid.new(invalid)
        end

        original.call(attrs)
      end

      expect { source.poll! }.to change(Job, :count).by(1)

      expect(Job.find_by!(input_source: source).external_ref).to eq("valid-id")
      expect(repository.reload.last_poll_status).to eq("ok")
      expect(repository.poll_issue_errors).to contain_exactly(
        include(
          "issue_number" => "LIN-41",
          "issue_title" => "Poison",
          "error_class" => "ActiveRecord::RecordInvalid",
          "error_message" => include("invalid Linear issue")
        )
      )
    end

    it "clears a quarantined Linear issue after a later successful ingestion" do
      issue = linear_issue(id: "retry-id", identifier: "LIN-43", title: "Retry")
      stub_linear_issues([ issue ])
      repository.record_poll_issue_error!(issue_number: "LIN-43", issue_title: "Retry", error: StandardError.new("temporary"))

      expect { source.poll! }.to change(Job, :count).by(1)

      expect(repository.reload.poll_issue_errors).to eq([])
    end

    it "returns early without error when LinearClient returns nil (rate-limited)" do
      linear_request.to_return(status: 429)
      expect { source.poll! }.not_to raise_error
      expect(repository.reload.last_poll_status).to eq("ok")
    end

    it "raises when team_id is not configured" do
      source.config = source.config.merge("team_id" => "")
      expect { source.poll! }.to raise_error(RuntimeError)
      expect(repository.reload.last_poll_status).to eq("failed")
    end

    it "passes label_name to the client when label_filter is configured" do
      source.config = source.config.merge("label_filter" => "syrus")
      request = linear_request.with(headers: { "Authorization" => "lin_api_test" }) do |req|
        query, variables = JSON.parse(req.body).values_at("query", "variables")
        query.match?(/labels\s*:/) && variables.values_at("teamId", "labelName") == %w[TEAM-123 syrus]
      end.to_return(body: { data: { issues: { nodes: [] } } }.to_json)
      source.poll!
      expect(request).to have_been_requested
    end

    it "ingests an Epic declaration without creating a Job" do
      epic_issue = linear_issue(description: epic_marker("Big feature rollout"))
      stub_linear_issues([ epic_issue ])

      expect { source.poll! }.to change(Epic, :count).by(1).and change(Job, :count).by(0)

      epic = Epic.last
      expect(epic.title).to eq("Big feature rollout")
      expect(epic.repository).to eq(repository)
      expect(epic.github_issue_url).to eq("linear:issue:#{epic_issue['id']}")
      expect(epic.origin).to eq("linear_issue")
    end

    it "attaches a child marker using the explicit Linear issue reference" do
      epic_issue = linear_issue(id: "epic-parent", identifier: "LIN-10", description: epic_marker("Rollout"))
      child_issue = linear_issue(id: "child", identifier: "LIN-11", description: epic_marker("linear:issue:epic-parent"))
      stub_linear_issues([ epic_issue, child_issue ])

      source.poll!

      epic = Epic.find_by!(github_issue_url: "linear:issue:epic-parent")
      expect(Job.find_by!(external_ref: "child").epic).to eq(epic)
    end

    it "ignores a Linear marker targeting an operator-created Epic and records why" do
      epic = Factories.epic(user: user, repository: repository, github_issue_url: "linear:issue:manual")
      child_issue = linear_issue(id: "child", description: epic_marker("linear:issue:manual"))
      stub_linear_issues([ child_issue ])

      WorkflowActivity.synchronously { source.poll! }

      job = Job.find_by!(external_ref: "child")
      expect(job.epic).to be_nil
      expect(WorkflowActivityEvent.where(job: job).pluck(:message)).to include(a_string_including("Epic marker ignored", "not created from a linear issue"))
      expect(epic.reload.origin).to eq("operator")
    end

    it "does not route natural-language Epic lines" do
      issue = linear_issue(description: "Epic: Big feature rollout")
      stub_linear_issues([ issue ])

      expect { source.poll! }.to change(Job, :count).by(1).and change(Epic, :count).by(0)

      job = Job.find_by!(input_source: source, external_ref: issue["id"])
      expect(job.issue_body).to eq("Epic: Big feature rollout")
    end

    it "does not merge two distinct Epic declarations from different Linear issues" do
      first = linear_issue(id: "epic-a", identifier: "LIN-10", description: epic_marker("Feature A"))
      second = linear_issue(id: "epic-b", identifier: "LIN-11", description: epic_marker("Feature B"))
      stub_linear_issues([ first, second ])

      expect { source.poll! }.to change(Epic, :count).by(2)

      titles = Epic.last(2).map(&:title)
      expect(titles).to contain_exactly("Feature A", "Feature B")
    end

    it "does not duplicate the Epic when the same declaration issue is polled again" do
      epic_issue = linear_issue(id: "epic-c", description: epic_marker("Feature C"))
      stub_linear_issues([ epic_issue ])
      source.poll!

      expect { source.poll! }.not_to change(Epic, :count)
    end
  end

  describe "#issues_ingested_count" do
    it "returns 0 when no jobs have been ingested" do
      expect(source.issues_ingested_count).to eq(0)
    end

    it "counts jobs created by this source" do
      stub_linear_issues([ linear_issue ])
      source.poll!
      expect(source.issues_ingested_count).to eq(1)
    end
  end
end
