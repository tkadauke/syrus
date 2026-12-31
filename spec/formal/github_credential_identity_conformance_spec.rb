require "rails_helper"

# Conformance for GithubCredentialIdentity.select. Each fixture row drives the
# real factories: `api` calls GithubClient.for, `authorship` calls
# GithubClient.for_authorship, and a failed App token mint exercises the PAT
# fallback. Captured credentials may later disappear, so the fixture includes
# both PAT removal and an App captured earlier becoming inactive.
RSpec.describe "GitHub credential identity model conformance" do
  cases = FormalConformance.cases("github_credential_identity")

  it "covers every reachable selection input" do
    expect_input_coverage(cases, flags: %w[appActive appSucceeds ownerPat], mode: %w[app pat], operation: %w[api authorship])
    expect(cases).to include(include("mode" => "pat", "ownerPat" => false))
  end

  cases.each do |example|
    mode, operation, app_active, app_succeeds, owner_pat =
      example.values_at("mode", "operation", "appActive", "appSucceeds", "ownerPat")

    it "selects #{example.fetch('identity')} for #{operation}, #{mode}, app active=#{app_active}, app succeeds=#{app_succeeds}, owner PAT=#{owner_pat}" do
      owner = Factories.user(github_token: owner_pat ? "ghp_owner" : nil)
      installation = Factories.installation(
        user: owner,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now,
        removed_at: app_active ? nil : Time.current
      )
      repository = Factories.repository(user: owner, installation: installation)
      job = Factories.job_record(repository: repository, user: owner, credential_mode: mode)
      job.update!(credential_mode: mode)
      allow(repository).to receive(:installation).and_return(installation)
      allow(installation).to receive(:fresh_token).and_raise(Octokit::Unauthorized) if app_active && !app_succeeds

      client = if operation == "authorship"
        GithubClient.for_authorship(repository: repository, job: job)
      else
        GithubClient.for(repository: repository, user: job.user)
      end

      identity = client.auth_source == :installation ? "app" : "owner_pat"
      expect(identity).to eq(example.fetch("identity"))
      expect(selection_route(example, identity)).to eq(example.fetch("route"))
      expect(job.reload.credential_mode).to eq(example.fetch("mode_after"))
    rescue ArgumentError, Octokit::Unauthorized, Octokit::NotFound
      expect(example.fetch("identity")).to eq("unavailable")
      expect(example.fetch("route")).to eq("unavailable")
      expect(job.reload.credential_mode).to eq(example.fetch("mode_after"))
    end
  end

  def selection_route(example, identity)
    return "unavailable" if identity == "unavailable"
    return "captured_app" if identity == "app" && example.fetch("mode") == "app"
    return "pat_api_app_preference" if identity == "app"
    return "captured_owner_pat" if example.fetch("mode") == "pat"

    "app_to_owner_pat_fallback"
  end
end
