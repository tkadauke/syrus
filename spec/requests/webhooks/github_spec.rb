require "rails_helper"

RSpec.describe "GitHub webhook", type: :request do
  include ActiveJob::TestHelper

  let(:secret) { "whsec" }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }

  def stub_syrus_yml(content)
    stub_repository_content(repository, files: { SyrusYml::CONFIG_FILE => content })
  end

  def deliver(payload, event: "push", secret: self.secret)
    body = payload.to_json
    headers = { "CONTENT_TYPE" => "application/json", "X-GitHub-Event" => event }
    headers["X-Hub-Signature-256"] = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}" if secret
    post "/webhooks/github", params: body, headers: headers
  end

  def push_payload(ref: "refs/heads/main")
    { ref: ref, repository: { full_name: repository.slug } }
  end

  before { stub_const("ENV", ENV.to_hash.merge("SYRUS_GITHUB_WEBHOOK_SECRET" => secret)) }

  it "enqueues deploy admission for a default-branch push when push is opted in" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  mode: continuous\n  trigger: [syrus_landing, push]\n")

    expect { deliver(push_payload) }.to have_enqueued_job(MaybeDeployJob).with(repository.id)
    expect(response).to have_http_status(:accepted)
  end

  it "ignores a push when the repository did not opt in" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  mode: continuous\n")

    expect { deliver(push_payload) }.not_to have_enqueued_job(MaybeDeployJob)
  end

  it "ignores pushes to other branches" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  mode: continuous\n  trigger: push\n")

    expect { deliver(push_payload(ref: "refs/heads/feature")) }.not_to have_enqueued_job(MaybeDeployJob)
  end

  it "rejects a bad signature" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n  mode: continuous\n  trigger: push\n")

    expect { deliver(push_payload, secret: "wrong") }.not_to have_enqueued_job(MaybeDeployJob)
    expect(response).to have_http_status(:unauthorized)
  end

  it "is disabled when no secret is configured" do
    stub_const("ENV", ENV.to_hash.merge("SYRUS_GITHUB_WEBHOOK_SECRET" => ""))

    deliver(push_payload)
    expect(response).to have_http_status(:not_found)
  end
end
