require "rails_helper"
require "ostruct"

# The plugin fixture covers every interleaving of two polls that both snapshot
# the issue before creation. Each Fiber runs a real plugin poll; resuming after
# the snapshot exercises create_issue_job_once's locked live re-check.
RSpec.describe "GitHub source IssueIngestion model conformance" do
  cases = FormalConformance.cases("issue_ingestion")

  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus", polling_enabled: true)
  end
  let(:issue) do
    OpenStruct.new(
      number: 42, state: "open", pull_request: nil, title: "Issue 42", body: "", updated_at: Time.current,
      user: OpenStruct.new(login: "reporter"), labels: [ OpenStruct.new(name: "syrus") ]
    )
  end

  before do
    stub_no_workflow_judges
    allow_any_instance_of(GithubClient).to receive(:list_all_issues).and_return([ issue ])
    allow_any_instance_of(GithubClient).to receive(:linked_open_prs_for_issues).and_return({})
    allow_any_instance_of(InputSources::Github).to receive(:latest_jobs_by_issue_number).and_wrap_original do |original, *args|
      snapshot = original.call(*args)
      Fiber.yield(:snapshot)
      snapshot
    end
  end

  it "covers every valid two-poll interleaving" do
    expect(cases.size).to eq(6)
    expect(cases.map { |example| example["events"] }.uniq.size).to eq(6)
    cases.each do |example|
      expect(example["events"].map { |event| event["poll"] }.tally).to eq(0 => 2, 1 => 2)
    end
  end

  cases.each do |example|
    events, jobs = example.values_at("events", "jobs")
    order = events.map { |event| "#{event['event']} #{event['poll']}" }.join(", ")

    it "leaves #{jobs} Job(s) after #{order}" do
      polls = [ 0, 1 ].map { Fiber.new { repository.github_input_source.poll!(force: true) } }
      events.each do |event|
        fiber = polls.fetch(event.fetch("poll"))
        result = fiber.resume
        if event.fetch("event") == "snapshot"
          expect(result).to eq(:snapshot)
        else
          expect(fiber).not_to be_alive
        end
      end

      expect(Job.where(repository: repository, issue_number: 42).count).to eq(jobs)
    end
  end
end
