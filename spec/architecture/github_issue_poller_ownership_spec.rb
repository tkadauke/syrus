require "rails_helper"

RSpec.describe "GitHub issue poller ownership" do
  it "schedules only the input-source poller" do
    tasks = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).fetch("default")
    pollers = tasks.select { |_key, entry| entry["class"] == "PollAllInputSourcesJob" }

    expect(pollers.keys).to eq([ "poll_input_sources" ])
    expect(tasks.values.filter_map { |entry| entry["class"] }).not_to include("PollAllRepositoriesJob")
  end

  it "keeps GitHub issue-list ingestion in the github_source plugin" do
    offenders = Rails.root.glob("app/**/*.rb").select do |path|
      source = path.read
      source.match?(/list_all_issues|issues_with_label/) && source.match?(/Job(?:Record)?\.create!|create_issue_job_once/)
    end

    expect(offenders).to be_empty
    expect(Rails.root.join("plugins/github_source/app/models/input_sources/github.rb").read).to include(
      "list_all_issues", "create_issue_job_once"
    )
  end
end
