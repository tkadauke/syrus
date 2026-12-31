require "rails_helper"

RSpec.describe "Scheduled Tasks CLI commands", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:task) do
    ScheduledTasks::Task.create!(repository: repository, user: user, name: "Weekly tests", kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "skip", prompt: "Write tests.")
  end

  before do
    PluginRecord.find_by!(name: "scheduled_tasks").update!(enabled: true)
    sign_in_as(user)
  end

  it "returns the former show text shape" do
    post "/api/v1/app/cli_commands/execute", params: { plugin: "scheduled_tasks", path: %w[schedule show], args: [ task.id.to_s ] }, as: :json

    expect(response.parsed_body.dig("result", "text")).to include("Schedule ##{task.id}: Weekly tests", "Repository: acme/widgets", "Prompt:\n  Write tests.", "Recent jobs:\n  none")
  end

  it "returns the created Job slug when firing" do
    post "/api/v1/app/cli_commands/execute", params: { plugin: "scheduled_tasks", path: %w[schedule run], args: [ task.id.to_s ] }, as: :json

    job = task.jobs.sole
    expect(response.parsed_body.dig("result", "text")).to eq("Created #{job.slug}")
  end
end
