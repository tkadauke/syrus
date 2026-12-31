require "rails_helper"

RSpec.describe JobMetadataRefreshApplier do
  let_it_be(:user) { Factories.user(github_token: "ghp_test", github_handle: "octavia") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", pr_cost_footer_enabled: true) }
  let_it_be(:job) do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: "Pin provider creation",
      issue_body: "Pin chat provider at creation.",
      pr_number: 9
    )
  end
  let(:workflow) do
    Workflow.create!(
      job: job,
      trigger_kind: "chat_feedback",
      state: "running",
      agent_provider: "codex",
      artifacts: {
        "job_metadata" => {
          "changed" => true,
          "title" => "Preserve provider switching",
          "summary" => "The Job now preserves explicit provider switching.",
          "pr_body" => "Preserves explicit provider switching while keeping the selected provider pinned by default.",
          "test_plan" => {
            "steps" => [ "Run bin/rspec spec/services/chat_provider_spec.rb" ],
            "notes" => "Check the provider switch affordance."
          },
          "intent_revision_reason" => "Chat feedback changed the effective scope."
        }
      }
    )
  end
  let(:pr_url) { "https://api.github.com/repos/#{repository.slug}/pulls/#{job.pr_number}" }

  before do
    stub_request(:get, pr_url).to_return(headers: { "Content-Type" => "application/json" },
                                         body: { title: "Old PR title", body: "Old PR body" }.to_json)
    stub_request(:patch, pr_url).to_return(status: 200)
  end

  it "keeps the Job definition frozen while updating managed PR metadata and the audit artifact" do
    workflow # materialize before spying so creation events do not pollute the assertion
    job.update!(state: "running")
    allow(Syrus::Events).to receive(:publish).and_call_original

    client = GithubClient.for(repository: repository, user: user)
    headers = { "Content-Type" => "application/json", "Cache-Control" => "private, max-age=3600", "ETag" => '"stale"' }
    stub_request(:get, pr_url).to_return(
      { headers: headers, body: { title: "Cached title" }.to_json },
      { headers: { "Content-Type" => "application/json" }, body: { title: "Live title", body: "Live body" }.to_json }
    )
    client.pull_request(repository.slug, job.pr_number)
    expect(client.pull_request(repository.slug, job.pr_number).title).to eq("Cached title")

    result = described_class.new(workflow, client: client).call

    expect(result).to eq("applied refreshed Job metadata")
    expect(job.reload.issue_title).to eq("Pin provider creation")
    expect(WebMock).to have_requested(:patch, pr_url).with { |request|
      payload = JSON.parse(request.body)
      expect(payload.fetch("title")).to eq("Preserve provider switching")
      body = payload.fetch("body")
      expect(body).to include("Preserves explicit provider switching")
      expect(body).to include("## Test Plan")
      expect(body).to include("syrus checkout #{job.slug}")
      expect(body).to include("Triggered by @octavia")
      expect(body).to include(PrCostFooter::START_MARKER)
    }
    expect(workflow.reload.artifact("job_metadata_applied")).to include(
      "changed" => true,
      "before" => include("job_title" => "Pin provider creation", "pr_title" => "Live title", "pr_body" => "Live body"),
      "after" => include("title" => "Preserve provider switching")
    )
    expect(Syrus::Events).to have_received(:publish).with("job.upserted", hash_including(job_id: job.id)).at_least(:once)
  end

  it "does not update canonical metadata when changed=false" do
    workflow.set_artifact!("job_metadata", {
      "changed" => false,
      "intent_revision_reason" => "Only fixed a spelling mistake."
    })

    allow(Syrus::Events).to receive(:publish).and_call_original

    result = described_class.new(workflow).call

    expect(WebMock).not_to have_requested(:patch, pr_url)
    expect(Syrus::Events).not_to have_received(:publish).with("job.upserted", anything)

    expect(result).to eq("metadata refresh made no canonical changes")
    expect(job.reload.issue_title).to eq("Pin provider creation")
    expect(workflow.reload.artifact("job_metadata_applied")).to include(
      "changed" => false,
      "reason" => "Only fixed a spelling mistake."
    )
  end

  it "leaves issue-backed Job titles untouched while updating the PR title" do
    job.update!(kind: "issue", issue_number: 42, issue_title: "Original issue title")
    allow(Syrus::Events).to receive(:publish).and_call_original

    described_class.new(workflow).call

    expect(job.reload.issue_title).to eq("Original issue title")
    # The Job row never changes here, so this announcement can only come from
    # the applier itself -- without it the refreshed summary is never picked up.
    expect(Syrus::Events).to have_received(:publish).with("job.upserted", hash_including(job_id: job.id)).at_least(:once)
    expect(WebMock).to have_requested(:patch, pr_url).with(body: hash_including(
      title: "Preserve provider switching", body: kind_of(String)
    ))
  end
end
