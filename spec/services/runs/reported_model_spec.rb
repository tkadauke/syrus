require "rails_helper"

RSpec.describe Runs::ReportedModel do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job(repository: repository, user: user) }
  let(:run) { job.initial_run.tap { |initial| initial.update!(model: nil) } }

  it "records the reported model on a Run that had none" do
    described_class.record!(run, " gpt-6.3-astra ")

    expect(run.model).to eq("gpt-6.3-astra")
    expect(run).not_to be_changed
    expect(run.reload.model).to eq("gpt-6.3-astra")
  end

  it "never replaces a model already recorded" do
    run.update!(model: "claude-pinned")

    described_class.record!(run, "claude-other")

    expect(run.reload.model).to eq("claude-pinned")
  end

  it "ignores a blank report" do
    described_class.record!(run, " ")

    expect(run.reload.model).to be_nil
  end
end
