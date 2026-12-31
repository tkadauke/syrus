require "rails_helper"

RSpec.describe GenerateJobTitleJob, type: :job do
  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) do
    Factories.job_record(
      user: user,
      repository: repository,
      agent_provider: "claude",
      kind: "direct",
      issue_number: nil,
      issue_title: GenerateJobTitleJob::PENDING_TITLE,
      issue_body: "Repair the checkout flow.",
      title_pending: true
    )
  end

  let(:requests) { [] }

  def stub_title_agent(title: nil)
    allow(RunJob).to receive(:agent_runner).and_return(lambda do |**request|
      requests << request
      AgentInvocation::Result.new(
        session_id: nil, final_text: { title: title }.to_json, turns: 1, exit_status: title ? 0 : 1,
        timed_out: false, is_error: title.nil?, outcome: title ? "success" : "error"
      )
    end)
  end

  before { allow(AppEvents).to receive(:broadcast).and_call_original }

  def expect_title_update
    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user: user, type: "job.updated", resource: "job", id: job.id, revision: kind_of(Integer),
      changed: include("issue_title", "title_pending")
    )).at_least(:once)
  end

  it "sets the generated title, clears the pending flag, and broadcasts", :app_events do
    stub_title_agent(title: "Checkout Flow Repair")

    described_class.perform_now(job)

    expect(requests).to include(hash_including(prompt: include(job.issue_body, repository.slug)))
    expect_title_update

    job.reload
    expect(job.issue_title).to eq("Checkout Flow Repair")
    expect(job).not_to be_title_pending
  end

  it "sets a fallback title, clears the pending flag, broadcasts, and re-raises on failure", :app_events do
    stub_title_agent

    expect {
      described_class.perform_now(job)
    }.to raise_error(GenerateJobTitleJob::TitleGenerationFailed)
    expect(requests).not_to be_empty
    expect_title_update

    job.reload
    expect(job.issue_title).to eq(described_class::FALLBACK_TITLE)
    expect(job).not_to be_title_pending
  end

  it "does nothing when the title is no longer pending" do
    job.update!(issue_title: "Already named", title_pending: false)

    stub_title_agent(title: "Unwanted title")

    described_class.perform_now(job)

    expect(requests).to be_empty
    expect(job.reload.issue_title).to eq("Already named")
  end

  it "does not replace a pending title after execution starts" do
    job.update!(state: "running")
    stub_title_agent(title: "Late generated title")

    described_class.perform_now(job)

    expect(requests).not_to be_empty
    expect(job.reload).to have_attributes(
      issue_title: GenerateJobTitleJob::PENDING_TITLE,
      title_pending: false
    )
  end
end
