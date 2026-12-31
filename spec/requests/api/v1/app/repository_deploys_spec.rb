require "rails_helper"

RSpec.describe "App API repository deploy", type: :request do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }

  def stub_syrus_yml(content)
    stub_repository_content(repository, files: content ? { SyrusYml::CONFIG_FILE => content } : {})
  end

  it "enqueues deploy admission with no Job, defaulting to the default-branch head" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n")
    sign_in_as(user)

    expect {
      post "/api/v1/app/repositories/#{repository.id}/deploy", as: :json
    }.to have_enqueued_job(MaybeDeployJob).with(repository.id, sha: nil, explicit: true)
    expect(Job.where(repository: repository).count).to eq(0)

    expect(response).to have_http_status(:accepted)
  end

  it "pins an explicit sha" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n")
    sign_in_as(user)

    expect {
      post "/api/v1/app/repositories/#{repository.id}/deploy", params: { sha: "abc1234" }, as: :json
    }.to have_enqueued_job(MaybeDeployJob).with(repository.id, sha: "abc1234", explicit: true)
  end

  it "rejects a malformed sha" do
    stub_syrus_yml("deploy:\n  run: bin/deploy\n")
    sign_in_as(user)

    expect {
      post "/api/v1/app/repositories/#{repository.id}/deploy", params: { sha: "not-a-sha" }, as: :json
    }.not_to have_enqueued_job(MaybeDeployJob)
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "rejects a repository with no deploy block" do
    stub_syrus_yml("prepare:\n  - bundle install\n")
    sign_in_as(user)

    expect {
      post "/api/v1/app/repositories/#{repository.id}/deploy", as: :json
    }.not_to have_enqueued_job(MaybeDeployJob)
    expect(response).to have_http_status(:unprocessable_content)
  end
end
