require "rails_helper"

RSpec.describe "implementation prompt origins" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  it "renders issue, direct, and scheduled context through one canonical contract" do
    issue = Struct.new(:title, :body).new("Issue-specific title", "Issue-specific body")
    task = ScheduledTasks::Task.create!(
      user: user, repository: repository, name: "Nightly sweep",
      prompt: "Scheduled-specific instruction for {{repo_slug}}.",
      kind: "cron", cron_expression: "0 2 * * *", pr_pileup_policy: "skip"
    )

    prompts = {
      issue: Prompts::Implement.new(issue: issue).to_s,
      direct: Prompts::DirectJob.new(prompt: "Direct-specific instruction.").to_s,
      scheduled: ScheduledTasks::Prompt.new(scheduled_task: task, fired_at: Time.utc(2026, 1, 2)).to_s
    }

    prompts.each_value do |prompt|
      expect(prompt.scan("# Syrus implementation contract").length).to eq(1)
      expect(prompt).to include(Prompts::GitSafety::TEXT)
      expect(prompt).to include(Prompts::ShellCommandExecutionContract::TEXT)
      expect(prompt).to include("DO NOT call `submit_summary`")
    end
    expect(prompts[:issue]).to include("Issue-specific title", "Issue-specific body", "GitHub-sourced content trust boundary")
    expect(prompts[:direct]).to include("Direct-specific instruction.")
    expect(prompts[:scheduled]).to include("Scheduled-specific instruction for acme/widgets.", "Fired at: 2026-01-02T00:00:00Z")
  end
end
