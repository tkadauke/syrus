require "rails_helper"
require "ostruct"

RSpec.describe GithubClient do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  describe "#update_branch_ref" do
    it "refuses a force update when the branch moved after the expected SHA was observed" do
      Dir.mktmpdir("leased-ref-remote") do |remote|
        Dir.mktmpdir("leased-ref-seed") do |seed|
          system("git", "init", "--quiet", "--bare", remote, exception: true)
          system("git", "init", "--quiet", "-b", "main", seed, exception: true)
          system("git", "-C", seed, "config", "user.email", "spec@example.test", exception: true)
          system("git", "-C", seed, "config", "user.name", "Spec", exception: true)
          3.times do |index|
            File.write(File.join(seed, "value"), index.to_s)
            system("git", "-C", seed, "add", "value", exception: true)
            system("git", "-C", seed, "commit", "--quiet", "-m", "commit #{index}", exception: true)
          end
          target_sha = `git -C #{Shellwords.escape(seed)} rev-parse HEAD~2`.strip
          expected_sha = `git -C #{Shellwords.escape(seed)} rev-parse HEAD~1`.strip
          concurrent_sha = `git -C #{Shellwords.escape(seed)} rev-parse HEAD`.strip
          system("git", "-C", seed, "push", "--quiet", remote,
                 "#{target_sha}:refs/syrus/checkpoints/runs/1",
                 "#{concurrent_sha}:refs/heads/feature", exception: true)
          allow(repository).to receive(:authenticated_push_url).with("ghp_test_token").and_return(remote)

          client = described_class.new(user: user, repository: repository)
          expect {
            client.update_branch_ref(
              repository.slug, "feature", target_sha,
              expected_sha: expected_sha, source_ref: "refs/syrus/checkpoints/runs/1"
            )
          }.to raise_error(GithubClient::RefLeaseFailed)

          expect(`git --git-dir=#{Shellwords.escape(remote)} rev-parse refs/heads/feature`.strip).to eq(concurrent_sha)
        end
      end
    end
  end

  describe "#close_pull_request" do
    it "is idempotent when GitHub reports that the PR is already closed or gone" do
      stub_request(:patch, "https://api.github.com/repos/acme/widgets/pulls/12")
        .to_return(status: 422, headers: { "Content-Type" => "application/json" }, body: { message: "Validation Failed" }.to_json)

      expect(described_class.new(user).close_pull_request(repository.slug, 12)).to be(true)
    end
  end

  it "raises when the user has no github_token" do
    bare = Factories.user
    expect { GithubClient.new(bare) }.to raise_error(GithubCredentialsUnavailable)
  end

  describe "#repository_default_branch" do
    it "returns the repository metadata default branch" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { default_branch: "trunk" }.to_json
        )

      expect(described_class.new(user).repository_default_branch("acme/widgets")).to eq("trunk")
    end
  end

  describe "#open_pull_request_for_head" do
    it "uses the uncached client when the caller needs an idempotency read" do
      # A head unique to this example keeps its HTTP cache key from being
      # shared with (or pre-populated by) other examples in the same process.
      head = "acme:syrus/issue-#{SecureRandom.hex(6)}"
      headers = { "Content-Type" => "application/json", "Cache-Control" => "private, max-age=3600", "ETag" => '"empty"' }
      stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls")
        .with(query: hash_including(state: "open", base: "main", head: head))
        .to_return({ headers: headers, body: "[]" }, { headers: headers, body: [ { number: 42 } ].to_json })
      client = described_class.new(user)
      options = { base: "main", head: head }

      expect(client.open_pull_request_for_head(repository.slug, **options)).to be_nil
      expect(client.open_pull_request_for_head(repository.slug, **options)).to be_nil
      expect(client.open_pull_request_for_head(repository.slug, **options, bypass_cache: true).number).to eq(42)
    end
  end

  describe ".for" do
    it "records GitHub API usage by credential, repository, and operation" do
      reset_at = 1.hour.from_now.change(usec: 0)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(
          status: 200,
          headers: {
            "Content-Type" => "application/json",
            "X-RateLimit-Remaining" => "4999",
            "X-RateLimit-Limit" => "5000",
            "X-RateLimit-Reset" => reset_at.to_i.to_s,
            "X-RateLimit-Resource" => "core"
          },
          body: { number: 42, title: "PAT path" }.to_json
        )

      GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      usage = GithubApiUsageRollup.sole
      expect(usage.auth_source).to eq("pat")
      expect(usage.user).to eq(user)
      expect(usage.repository).to eq(repository)
      expect(usage.operation).to eq("fetch_issue")
      expect(usage.request_count).to eq(1)
      expect(usage.last_remaining).to eq(4999)
    end

    it "uses an active installation token before the user's PAT" do
      installation = Factories.installation(
        user: user,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      repository.update!(installation: installation)
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "Bot path" }.to_json)

      GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "records installation rate-limit exhaustion on the installation instead of the user" do
      reset_at = 30.minutes.from_now.change(usec: 0)
      installation = Factories.installation(
        user: user,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      repository.update!(installation: installation)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(
          status: 403,
          headers: {
            "Content-Type" => "application/json",
            "X-RateLimit-Remaining" => "0",
            "X-RateLimit-Limit" => "5000",
            "X-RateLimit-Reset" => reset_at.to_i.to_s,
            "X-RateLimit-Resource" => "core"
          },
          body: { message: "API rate limit exceeded for installation ID 123" }.to_json
        )

      expect {
        GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)
      }.to raise_error(Octokit::Forbidden)

      expect(installation.reload).to be_gh_api_blocked
      expect(installation.gh_rate_limit_remaining).to eq(0)
      expect(installation.gh_rate_limit_limit).to eq(5000)
      expect(installation.gh_rate_limit_resource).to eq("core")
      expect(installation.gh_rate_limit_reset_at.to_i).to eq(reset_at.to_i)
      expect(user.reload).not_to be_gh_api_blocked
      expect(user.gh_rate_limit_remaining).to be_nil
    end

    it "falls back to the user's PAT when the repository has no active installation" do
      installation = Factories.installation(
        user: user,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now,
        removed_at: Time.current
      )
      repository.update!(installation: installation)
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "PAT path" }.to_json)

      GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "falls back to PAT when the installation cannot access the repository" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(
        user: user,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      allow(installation).to receive(:invalidate_cached_token!)
      allow(installation).to receive(:fresh_token).and_return("install-token")
      repository.update!(installation: installation)
      job = Factories.job(repository: repository, user: user, kind: "main_grader", issue_number: nil)
      workflow = job.workflows.create!(user: user, trigger_kind: "main_grader", agent_provider: job.agent_provider)
      step = workflow.steps.create!(kind: "implement", position: 1)
      run = step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind)
      expect(job.credential_mode).to eq("app")

      app_request = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)
      stub_request(:get, "https://api.github.com/repos/acme/widgets")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)
      pat_stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { number: 42, title: "PAT path" }.to_json)

      Thread.current[:syrus_current_run] = run
      GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      expect(app_request).to have_been_requested.once
      expect(pat_stub).to have_been_requested
      expect(job.reload.credential_mode).to eq("app")
      expect(GithubAuthFallbackDiagnostic.last).to have_attributes(
        repository: repository,
        installation: installation,
        run: run,
        operation_type: "api",
        error_status: 404,
        refresh_attempted: false,
        refresh_succeeded: false
      )
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "keeps App credential telemetry when the PAT fallback operation also fails" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "operator-syrus")
      installation = Factories.installation(
        user: user,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      allow(installation).to receive(:invalidate_cached_token!)
      allow(installation).to receive(:fresh_token).and_return("install-token")
      repository.update!(installation: installation)
      job = Factories.job(repository: repository, user: user, kind: "main_grader", issue_number: nil)
      workflow = job.workflows.create!(user: user, trigger_kind: "main_grader", agent_provider: job.agent_provider)
      step = workflow.steps.create!(kind: "implement", position: 1)
      run = step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind)
      expect(job.credential_mode).to eq("app")

      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(
          { status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: { number: 42, title: "App restored" }.to_json }
        )
      stub_request(:get, "https://api.github.com/repos/acme/widgets")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)

      Thread.current[:syrus_current_run] = run
      client = GithubClient.for(repository: repository, user: user)
      expect {
        client.fetch_issue(repository.slug, 42)
      }.to raise_error(Octokit::NotFound)

      expect(job.reload.credential_mode).to eq("app")
      expect(client.fetch_issue(repository.slug, 42).title).to eq("App restored")
      expect(client.auth_source).to eq(:installation)
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "raises a clear error when neither installation nor PAT is available" do
      bare = Factories.user
      repo = Factories.repository(user: bare)

      expect { GithubClient.for(repository: repo) }.to raise_error(GithubCredentialsUnavailable)
    end

    context "with membership-level installation" do
      it "prefers the user's membership installation over the repo-level installation" do
        repo_installation = Factories.installation(
          user: user,
          cached_token: "repo-install-token",
          cached_token_expires_at: 1.hour.from_now
        )
        repository.update!(installation: repo_installation)

        member_installation = Factories.installation(
          user: user,
          account_login: "member-acme",
          cached_token: "member-install-token",
          cached_token_expires_at: 1.hour.from_now
        )
        repository.repository_memberships.find_by!(user: user).update!(installation: member_installation)

        stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
          .with(headers: { "Authorization" => "token member-install-token" })
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                     body: { number: 42, title: "Member install path" }.to_json)

        GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

        expect(stub).to have_been_requested
      end

      it "falls back to the repo-level installation when membership has none" do
        repo_installation = Factories.installation(
          user: user,
          cached_token: "repo-install-token",
          cached_token_expires_at: 1.hour.from_now
        )
        repository.update!(installation: repo_installation)
        # existing membership from seed_owner_membership already has nil installation — no change needed

        stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
          .with(headers: { "Authorization" => "token repo-install-token" })
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                     body: { number: 42, title: "Repo install fallback" }.to_json)

        GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

        expect(stub).to have_been_requested
      end

      it "falls back to the user's PAT when the membership installation has been removed" do
        removed_installation = Factories.installation(
          user: user,
          account_login: "member-acme",
          cached_token: "member-install-token",
          cached_token_expires_at: 1.hour.from_now,
          removed_at: Time.current
        )
        repository.repository_memberships.find_by!(user: user).update!(installation: removed_installation)

        stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
          .with(headers: { "Authorization" => "token ghp_test_token" })
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                     body: { number: 42, title: "PAT fallback" }.to_json)

        GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

        expect(stub).to have_been_requested
      end
    end
  end

  describe ".for_authorship" do
    let(:installation) do
      Factories.installation(
        user: user,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
    end

    before do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      repository.update!(installation: installation)
    end

    it "uses the owner's PAT for an ordinary Job even though the App installation is active" do
      job = Factories.job(repository: repository, user: user, kind: "direct", issue_number: nil)
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "PAT path" }.to_json)

      GithubClient.for_authorship(repository: repository, job: job).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "uses the App installation for an ordinary Job when the owner has no connected PAT" do
      owner = Factories.user(github_token: nil)
      job = Factories.job(repository: repository, user: owner, kind: "direct", issue_number: nil)
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "Bot path" }.to_json)

      GithubClient.for_authorship(repository: repository, job: job).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "keeps using the captured App identity when the owner connects a PAT later" do
      owner = Factories.user(github_token: nil)
      job = Factories.job(repository: repository, user: owner, kind: "direct", issue_number: nil)
      expect(job.credential_mode).to eq("app")
      owner.update!(github_token: "ghp_connected_later")

      client = GithubClient.for_authorship(repository: repository, job: job)

      expect(client.auth_source).to eq(:installation)
      expect(client.access_token).to eq("install-token")
    end

    it "uses the App installation for an infrastructure-kind Job even though the owner has a connected PAT" do
      job = repository.jobs.create!(user: user, kind: "main_grader")
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "Bot path" }.to_json)

      GithubClient.for_authorship(repository: repository, job: job).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "uses the App installation for a system_kind-tagged Job even though the owner has a connected PAT" do
      job = repository.jobs.create!(
        user: user,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "Fix broken main branch"
      )
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "Bot path" }.to_json)

      GithubClient.for_authorship(repository: repository, job: job).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "falls back to the owner's PAT for an infrastructure-kind Job when the App installation is inactive" do
      installation.update!(removed_at: Time.current)
      job = repository.jobs.create!(user: user, kind: "main_grader")
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "PAT fallback path" }.to_json)

      GithubClient.for_authorship(repository: repository, job: job).fetch_issue(repository.slug, 42)

      expect(stub).to have_been_requested
    end

    it "raises a clear error for an infrastructure-kind Job when neither the App installation nor a PAT is available" do
      installation.update!(removed_at: Time.current)
      owner = Factories.user(github_token: nil)
      repo = Factories.repository(user: owner)
      job = repo.jobs.create!(user: owner, kind: "main_grader")

      expect { GithubClient.for_authorship(repository: repo, job: job) }.to raise_error(GithubCredentialsUnavailable)
    end
  end

  describe "HTTP cache store" do
    it "keeps GitHub response cache entries out of Rails.cache" do
      cache = described_class::ScopedCache.new("u#{user.id}")
      allow(Rails.cache).to receive(:read).and_call_original
      allow(Rails.cache).to receive(:write).and_call_original
      allow(Rails.cache).to receive(:delete).and_call_original

      cache.write("GET /repos/acme/widgets/issues", "cached-body", expires_in: 1.minute)

      expect(cache.read("GET /repos/acme/widgets/issues")).to eq("cached-body")
      cache.delete("GET /repos/acme/widgets/issues")
      expect(cache.read("GET /repos/acme/widgets/issues")).to be_nil
      expect(Rails.cache).not_to have_received(:read)
      expect(Rails.cache).not_to have_received(:write)
      expect(Rails.cache).not_to have_received(:delete)
    ensure
      cache&.delete("GET /repos/acme/widgets/issues")
    end
  end

  describe "installation token refresh" do
    before do
      AppSetting.current.update!(github_app_id: 123, github_app_private_key_pem: "stub-pem")
      allow(GithubAppClient).to receive(:app_jwt).and_return("app-jwt")
    end

    def stub_installation_token(token:, expires_at: 1.hour.from_now)
      stub_request(:post, "https://api.github.com/app/installations/987/access_tokens")
        .with(headers: { "Authorization" => "Bearer app-jwt" })
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { token: token, expires_at: expires_at.iso8601 }.to_json)
    end

    it "returns a resource 404 without refreshing when the installation can access the repository" do
      tokenless_user = Factories.user
      repo = Factories.repository(user: tokenless_user, owner: "acme", name: "missing-resource")
      installation = Factories.installation(
        user: tokenless_user,
        github_installation_id: 987,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      repo.update!(installation: installation)
      request = stub_request(:get, "https://api.github.com/repos/acme/missing-resource/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)
      access_probe = stub_request(:get, "https://api.github.com/repos/acme/missing-resource")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { full_name: "acme/missing-resource" }.to_json)

      expect {
        GithubClient.for(repository: repo, user: tokenless_user).fetch_issue(repo.slug, 42)
      }.to raise_error(Octokit::NotFound)

      expect(request).to have_been_requested.once
      expect(access_probe).to have_been_requested.once
      expect(WebMock).not_to have_requested(:post, "https://api.github.com/app/installations/987/access_tokens")
      expect(GithubAuthFallbackDiagnostic.count).to eq(0)
    end

    it "returns the cached token when it is not near expiry" do
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "cached-token",
        cached_token_expires_at: 10.minutes.from_now
      )

      expect(installation.fresh_token).to eq("cached-token")
      expect(WebMock).not_to have_requested(:post, "https://api.github.com/app/installations/987/access_tokens")
    end

    it "refreshes stale or near-expiry cached tokens" do
      stub_installation_token(token: "fresh-token")
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "stale-token",
        cached_token_expires_at: 4.minutes.from_now
      )

      expect(installation.fresh_token).to eq("fresh-token")
      expect(installation.reload.cached_token).to eq("fresh-token")
      expect(installation.cached_token_expires_at).to be > 50.minutes.from_now
    end

    it "allows concurrent refreshes; latest write wins" do
      stub_request(:post, "https://api.github.com/app/installations/987/access_tokens")
        .with(headers: { "Authorization" => "Bearer app-jwt" })
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { token: "fresh-one", expires_at: 1.hour.from_now.iso8601 }.to_json)
        .then
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { token: "fresh-two", expires_at: 1.hour.from_now.iso8601 }.to_json)
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "stale-token",
        cached_token_expires_at: 1.minute.ago
      )
      first = Installation.find(installation.id)
      second = Installation.find(installation.id)

      expect(first.fresh_token).to eq("fresh-one")
      expect(second.fresh_token).to eq("fresh-two")
      expect(installation.reload.cached_token).to eq("fresh-two")
    end
  end

  describe "#main_branch_check_runs_summary_for" do
    def github_actions_check(name:, status:, conclusion:, run_id:)
      {
        name: name, status: status, conclusion: conclusion,
        html_url: "https://github.com/acme/widgets/actions/runs/#{run_id}/job/#{run_id}99",
        output: { summary: nil, text: nil }, app: { slug: "github-actions" }
      }
    end

    def stub_actions(check_runs:, workflow_runs:, jobs: {})
      url = "https://api.github.com/repos/acme/widgets"
      headers = { "Content-Type" => "application/json" }
      stub_request(:get, "#{url}/commits/abc123/check-runs").with(query: hash_including({}))
        .to_return(headers: headers, body: { check_runs: check_runs }.to_json)
      stub_request(:get, "#{url}/actions/runs").with(query: hash_including(head_sha: "abc123"))
        .to_return(headers: headers, body: { workflow_runs: workflow_runs }.to_json)
      stub_request(:get, %r{/repos/acme/widgets/actions/jobs/\d+\z}).to_return do |request|
        job = jobs.fetch(request.uri.path.split("/").last) { { steps: [ { name: "Run", conclusion: "failure" } ], runner_name: "runner-1" } }
        { headers: headers, body: job.to_json }
      end
    end

    # Regression: with Actions billing exhausted, GitHub fails every job
    # without starting it; main must read inconclusive, never broken.
    it "treats an Actions job GitHub never started as inconclusive, not failed" do
      client = described_class.new(user)
      check_runs = [ github_actions_check(name: "rspec", status: "completed", conclusion: "failure", run_id: 222) ]
      workflow_runs = [ { id: 222, name: "CI", event: "push" } ]
      jobs = { "22299" => { steps: [], runner_name: "" } }
      stub_actions(check_runs:, workflow_runs:, jobs:)

      summary = client.main_branch_check_runs_summary_for("acme/widgets", "abc123")

      expect(summary).to include(any_failed?: false, any_cancelled?: true, all_passed?: false, failed_checks: [])
      expect(summary[:not_started_checks]).to contain_exactly(include(name: "rspec"))
    end

    it "ignores failed Release workflow checks when the regular CI workflow passed" do
      client = described_class.new(user)
      check_runs = [
        github_actions_check(name: "build / build-backend (amd64, ubuntu-latest, linux/amd64)", status: "completed", conclusion: "failure", run_id: 111),
        github_actions_check(name: "build / build-backend (arm64, ubuntu-24.04-arm, linux/arm64)", status: "completed", conclusion: "failure", run_id: 111),
        github_actions_check(name: "rspec", status: "completed", conclusion: "success", run_id: 222),
        github_actions_check(name: "react", status: "completed", conclusion: "success", run_id: 222)
      ]
      workflow_runs = [
        { id: 111, name: "Release", event: "workflow_dispatch" },
        { id: 222, name: "CI", event: "push" }
      ]
      stub_actions(check_runs: check_runs, workflow_runs: workflow_runs)

      summary = client.main_branch_check_runs_summary_for("acme/widgets", "abc123")

      expect(summary).to include(any?: true, pending?: false, any_failed?: false, all_passed?: true)
      expect(summary[:failed_checks]).to eq([])
    end

    it "treats failures from any push workflow name as main-branch CI failures" do
      client = described_class.new(user)
      check_runs = [
        github_actions_check(name: "rspec", status: "completed", conclusion: "failure", run_id: 222),
        github_actions_check(name: "react", status: "completed", conclusion: "success", run_id: 333)
      ]
      workflow_runs = [
        { id: 222, name: "Tests", event: "push" },
        { id: 333, name: "ci", event: "push" }
      ]
      stub_actions(check_runs: check_runs, workflow_runs: workflow_runs)

      summary = client.main_branch_check_runs_summary_for("acme/widgets", "abc123")

      expect(summary).to include(any?: true, pending?: false, any_failed?: true, all_passed?: false)
      expect(summary[:failed_checks]).to include(include(name: "rspec", conclusion: "failure"))
    end

    it "keeps Actions checks whose workflow run is missing from the lookup" do
      client = described_class.new(user)
      check_runs = [
        github_actions_check(name: "rspec", status: "completed", conclusion: "failure", run_id: 222)
      ]
      stub_actions(check_runs: check_runs, workflow_runs: [])

      summary = client.main_branch_check_runs_summary_for("acme/widgets", "abc123")

      expect(summary).to include(any?: true, any_failed?: true, all_passed?: false)
    end
  end

  describe "#ci_checks_for and #ci_job_log" do
    before do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc123/check-runs")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
          check_runs: [
            { name: "rspec", status: "completed", conclusion: "failure",
              html_url: "https://github.com/acme/widgets/actions/runs/111/job/222", output: { summary: "1 failure", text: nil } },
            { name: "codecov", status: "completed", conclusion: "failure",
              html_url: "https://codecov.io/gh/acme/widgets", output: { summary: nil, text: "coverage dropped" } }
          ]
        }.to_json)
    end

    it "lists every check with its Actions job id and output text, without fetching logs" do
      checks = described_class.new(user).ci_checks_for("acme/widgets", "abc123")

      expect(checks).to contain_exactly(
        include(name: "rspec", conclusion: "failure", summary: "1 failure", actions_job_id: 222),
        include(name: "codecov", output_text: "coverage dropped")
      )
      expect(checks.find { |check| check[:name] == "codecov" }).not_to have_key(:actions_job_id)
      expect(a_request(:get, %r{/actions/jobs/})).not_to have_been_made
    end

    it "reads one Actions job log on demand" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222/logs")
        .to_return(status: 302, headers: { "Location" => "https://productionresultssa3.blob.core.windows.net/actions-results/logs.txt?sig=abc" })
      stub_request(:get, "https://productionresultssa3.blob.core.windows.net/actions-results/logs.txt?sig=abc")
        .to_return(status: 200, body: "rspec failed: 1 example, 1 failure")

      expect(described_class.new(user).ci_job_log("acme/widgets", 222)).to eq("rspec failed: 1 example, 1 failure")
    end
  end

  describe "#check_runs_detail_for fetching Actions job logs" do
    let(:check_runs_body) do
      {
        check_runs: [
          {
            name: "rspec",
            status: "completed",
            conclusion: "failure",
            html_url: "https://github.com/acme/widgets/actions/runs/111/job/222",
            output: { summary: nil, text: nil }
          }
        ]
      }.to_json
    end

    let(:job_body) do
      {
        steps: [
          { name: "Set up job", conclusion: "success" },
          { name: "Run rspec", conclusion: "failure" }
        ]
      }.to_json
    end

    before do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc123/check-runs")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: check_runs_body)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: job_body)
    end

    it "follows the redirect to blob storage without leaking an Authorization header" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222/logs")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(
          status: 302,
          headers: { "Location" => "https://productionresultssa3.blob.core.windows.net/actions-results/logs.txt?sig=abc" }
        )
      blob_stub = stub_request(:get, "https://productionresultssa3.blob.core.windows.net/actions-results/logs.txt?sig=abc")
        .with { |request| !request.headers.key?("Authorization") }
        .to_return(status: 200, body: "rspec failed: 1 example, 1 failure")

      client = described_class.new(user)
      detail = client.check_runs_detail_for("acme/widgets", "abc123")

      expect(blob_stub).to have_been_requested
      expect(detail[:failed_checks].first[:log]).to eq("rspec failed: 1 example, 1 failure")
    end

    it "returns no log but does not blow up when the redirect target 400s" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222/logs")
        .to_return(status: 302, headers: { "Location" => "https://productionresultssa3.blob.core.windows.net/actions-results/logs.txt?sig=abc" })
      stub_request(:get, "https://productionresultssa3.blob.core.windows.net/actions-results/logs.txt?sig=abc")
        .to_return(status: 400, body: "Bad Request")

      client = described_class.new(user)
      detail = client.check_runs_detail_for("acme/widgets", "abc123")

      expect(detail[:failed_checks].first[:log]).to be_nil
    end

    # Regression: with Actions billing exhausted, GitHub marks every job
    # "failure" without starting it, and that held the landing gate as if the
    # change had broken CI.
    context "when GitHub did not start the job" do
      let(:job_body) { { steps: [], runner_name: "" }.to_json }

      it "reports it as not started rather than failed and does not fetch a log" do
        detail = described_class.new(user).check_runs_detail_for("acme/widgets", "abc123")

        expect(detail).to include(any_failed?: false, all_passed?: false, failed_checks: [])
        expect(detail[:not_started_checks]).to contain_exactly(include(name: "rspec", failure_kind: "ci_not_started"))
        expect(a_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222/logs")).not_to have_been_made
      end
    end

    context "when a check is still running" do
      let(:check_runs_body) do
        {
          check_runs: [
            {
              name: "rspec",
              status: "in_progress",
              conclusion: nil,
              html_url: "https://github.com/acme/widgets/actions/runs/111/job/222",
              output: { summary: nil, text: nil }
            }
          ]
        }.to_json
      end

      it "returns normalized pending checks so target health can avoid partial results" do
        detail = described_class.new(user).check_runs_detail_for("acme/widgets", "abc123")

        expect(detail).to include(pending?: true, completed_checks: [])
        expect(detail[:pending_checks]).to contain_exactly(include(name: "rspec", status: "in_progress"))
      end
    end
  end

  describe "installation-auth API fallback" do
    before do
      AppSetting.current.update!(github_app_id: 123, github_app_private_key_pem: "stub-pem")
      allow(GithubAppClient).to receive(:app_jwt).and_return("app-jwt")
    end

    def stub_installation_token(token:, expires_at: 1.hour.from_now)
      stub_request(:post, "https://api.github.com/app/installations/987/access_tokens")
        .with(headers: { "Authorization" => "Bearer app-jwt" })
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { token: token, expires_at: expires_at.iso8601 }.to_json)
    end

    it "refreshes a rejected cached installation token and retries once with App auth" do
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      repository.update!(installation: installation)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 401, headers: { "Content-Type" => "application/json" },
                   body: { message: "Bad credentials" }.to_json)
      stub_installation_token(token: "fresh-token")
      fresh_stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token fresh-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "Fresh App" }.to_json)

      issue = GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      expect(issue.title).to eq("Fresh App")
      expect(fresh_stub).to have_been_requested
      expect(installation.reload.cached_token).to eq("fresh-token")
      expect(GithubAuthFallbackDiagnostic.count).to eq(0)
    end

    it "falls back to PAT with diagnostics when the refreshed installation token still cannot access the repo" do
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      repository.update!(installation: installation)
      run = Factories.job(repository: repository, issue_number: 77).initial_run
      Thread.current[:syrus_current_run] = run
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 401, headers: { "Content-Type" => "application/json" },
                   body: { message: "Bad credentials" }.to_json)
      stub_installation_token(token: "fresh-token")
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token fresh-token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" },
                   body: { message: "Not Found" }.to_json)
      stub_request(:get, "https://api.github.com/repos/acme/widgets")
        .with(headers: { "Authorization" => "token fresh-token" })
        .to_return(status: 404, headers: { "Content-Type" => "application/json" },
                   body: { message: "Not Found" }.to_json)
      pat_stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "PAT fallback" }.to_json)

      issue = GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      expect(issue.title).to eq("PAT fallback")
      expect(pat_stub).to have_been_requested
      expect(installation.reload.removed_at).to be_nil
      diagnostic = GithubAuthFallbackDiagnostic.last
      expect(diagnostic).to have_attributes(
        repository_id: repository.id,
        installation_id: installation.id,
        github_installation_id: 987,
        operation_type: "api",
        error_class: "Octokit::NotFound",
        error_status: 404,
        refresh_attempted: true,
        refresh_succeeded: true,
        run_id: run.id
      )
      expect(run.job_logs.last).to have_attributes(kind: "github_auth_fallback")
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "falls back to PAT when initial token minting fails" do
      installation = Factories.installation(user: user, github_installation_id: 987)
      repository.update!(installation: installation)
      job = Factories.job(repository: repository, user: user, kind: "main_grader", issue_number: nil)
      workflow = job.workflows.create!(user: user, trigger_kind: "main_grader", agent_provider: job.agent_provider)
      step = workflow.steps.create!(kind: "implement", position: 1)
      run = step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind)
      expect(job.credential_mode).to eq("app")
      Thread.current[:syrus_current_run] = run
      stub_request(:post, "https://api.github.com/app/installations/987/access_tokens")
        .to_return(status: 404, headers: { "Content-Type" => "application/json" },
                   body: { message: "Not Found" }.to_json)
      pat_stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42")
        .with(headers: { "Authorization" => "token ghp_test_token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 42, title: "Fallback" }.to_json)

      issue = GithubClient.for(repository: repository, user: user).fetch_issue(repository.slug, 42)

      expect(issue.number).to eq(42)
      expect(pat_stub).to have_been_requested
      expect(job.reload.credential_mode).to eq("app")
      expect(installation.reload.removed_at).to be_nil
      expect(GithubAuthFallbackDiagnostic.last).to have_attributes(
        repository_id: repository.id,
        installation_id: installation.id,
        operation_type: "api_token_mint",
        error_class: "Octokit::NotFound",
        error_status: 404,
        refresh_attempted: true,
        refresh_succeeded: false
      )
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "re-raises a token-mint NotFound when no PAT fallback is available" do
      tokenless_user = Factories.user
      repo = Factories.repository(user: tokenless_user, owner: "acme", name: "tokenless")
      installation = Factories.installation(user: tokenless_user, github_installation_id: 987)
      repo.update!(installation: installation)
      stub_request(:post, "https://api.github.com/app/installations/987/access_tokens")
        .to_return(status: 404, headers: { "Content-Type" => "application/json" },
                   body: { message: "Not Found" }.to_json)

      expect { GithubClient.for(repository: repo, user: tokenless_user) }.to raise_error(Octokit::NotFound)
      expect(GithubAuthFallbackDiagnostic.last).to have_attributes(
        installation: installation,
        operation_type: "api_token_mint",
        error_class: "Octokit::NotFound"
      )
    end

    it "refreshes a stale installation token when fetching an Actions job log, then succeeds" do
      installation = Factories.installation(
        user: user,
        github_installation_id: 987,
        cached_token: "install-token",
        cached_token_expires_at: 1.hour.from_now
      )
      repository.update!(installation: installation)

      stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc123/check-runs")
        .with(query: hash_including({}), headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
          check_runs: [
            {
              name: "rspec", status: "completed", conclusion: "failure",
              html_url: "https://github.com/acme/widgets/actions/runs/111/job/222",
              output: { summary: nil, text: nil }
            }
          ]
        }.to_json)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
          steps: [ { name: "Run rspec", conclusion: "failure" } ]
        }.to_json)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222/logs")
        .with(headers: { "Authorization" => "token install-token" })
        .to_return(status: 401, headers: { "Content-Type" => "application/json" },
                   body: { message: "Bad credentials" }.to_json)
      stub_installation_token(token: "fresh-token")
      stub_request(:get, "https://api.github.com/repos/acme/widgets/actions/jobs/222/logs")
        .with(headers: { "Authorization" => "token fresh-token" })
        .to_return(status: 200, headers: { "Content-Type" => "text/plain" }, body: "rspec failed")

      client = GithubClient.for(repository: repository, user: user)
      detail = client.check_runs_detail_for("acme/widgets", "abc123")

      expect(detail[:failed_checks].first[:log]).to eq("rspec failed")
      expect(installation.reload.cached_token).to eq("fresh-token")
    end
  end

  describe "#issues_with_label", :vcr do
    it "lists labelled issues for a repo", vcr: { cassette_name: "poll_repository_job/lists_issues" } do
      issues = GithubClient.for(repository: repository, user: user).issues_with_label("acme/widgets", "syrus")
      numbers = issues.map(&:number)
      expect(numbers).to include(42, 43, 44, 45, 46)
    end
  end

  describe "#create_pull_request", :vcr do
    it "opens a PR through Octokit and returns the new resource",
       vcr: { cassette_name: "github_client/create_pull_request" } do
      pr = GithubClient.for(repository: repository, user: user).create_pull_request(
        "acme/widgets",
        base: "main",
        head: "syrus/issue-42-1",
        title: "hello",
        body: "there"
      )
      expect(pr.number).to eq(7)
      expect(pr.html_url).to eq("https://github.com/acme/widgets/pull/7")
    end
  end

  describe "raising content readers" do
    let(:client) { GithubClient.for(repository: repository, user: user) }
    let(:json) { { "Content-Type" => "application/json" } }

    def stub_contents(path, ref, status: 200, body:)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/contents/#{path}")
        .with(query: hash_including("ref" => ref))
        .to_return(status: status, headers: json, body: body.to_json)
    end

    describe "#file_bytes_at" do
      it "returns raw bytes with the blob SHA" do
        stub_contents("logo.png", "abc", body: { type: "file", encoding: "base64", size: 3, sha: "blob-sha", content: Base64.encode64("\x89PN".b) })

        expect(client.file_bytes_at("acme/widgets", "logo.png", "abc")).to eq(bytes: "\x89PN".b, size: 3, sha: "blob-sha")
      end

      it "fetches files past the contents API's inline limit through the blob API instead of returning them empty" do
        stub_contents("big.json", "abc", body: { type: "file", encoding: "none", size: 2_000_000, sha: "big-sha", content: "" })
        stub_request(:get, "https://api.github.com/repos/acme/widgets/git/blobs/big-sha")
          .to_return(status: 200, headers: json, body: { sha: "big-sha", encoding: "base64", content: Base64.encode64("{}") }.to_json)

        expect(client.file_bytes_at("acme/widgets", "big.json", "abc")[:bytes]).to eq("{}")
      end

      it "returns nil for a path that is not in the commit" do
        stub_contents("missing.txt", "abc", status: 404, body: { message: "Not Found" })
        stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc")
          .to_return(status: 200, headers: json, body: { sha: "abc", commit: { tree: { sha: "tree-sha" } } }.to_json)

        expect(client.file_bytes_at("acme/widgets", "missing.txt", "abc")).to be_nil
      end

      # Regression: GitHub answers a plain "Not Found" for a missing file AND
      # for a repository the credentials can no longer see (an app installation
      # that lost access to it). Both became nil, a final "no such file", so an
      # unreachable repository read as one without .syrus.yml. A 404 is a
      # missing file only once the commit itself is confirmed reachable.
      it "raises when the commit itself cannot be reached, which is not a missing file" do
        stub_contents(".syrus.yml", "abc", status: 404, body: { message: "Not Found" })
        stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc")
          .to_return(status: 404, headers: json, body: { message: "Not Found" }.to_json)

        expect { client.file_bytes_at("acme/widgets", ".syrus.yml", "abc") }.to raise_error(Octokit::NotFound)
      end

      it "raises for an unknown ref, which is not the same as a missing file" do
        stub_contents("a.txt", "nope", status: 404, body: { message: "No commit found for the ref nope" })
        stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/nope")
          .to_return(status: 404, headers: json, body: { message: "No commit found for SHA: nope" }.to_json)

        expect { client.file_bytes_at("acme/widgets", "a.txt", "nope") }.to raise_error(Octokit::NotFound)
      end
    end

    describe "#commit_tree_entries" do
      it "lists every entry with its type and mode" do
        stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc")
          .to_return(status: 200, headers: json, body: { sha: "abc", commit: { tree: { sha: "tree-sha" } } }.to_json)
        stub_request(:get, "https://api.github.com/repos/acme/widgets/git/trees/tree-sha")
          .with(query: hash_including("recursive" => "1"))
          .to_return(status: 200, headers: json, body: {
            truncated: false,
            tree: [
              { path: "lib", type: "tree", mode: "040000", sha: "t1" },
              { path: "lib/a.rb", type: "blob", mode: "100644", size: 12, sha: "b1" },
              { path: "vendor/dep", type: "commit", mode: "160000", sha: "c1" }
            ]
          }.to_json)

        result = client.commit_tree_entries("acme/widgets", "abc")

        expect(result[:truncated]).to be(false)
        expect(result[:entries]).to include({ path: "lib/a.rb", type: "blob", mode: "100644", size: 12, sha: "b1" },
                                            { path: "vendor/dep", type: "commit", mode: "160000", size: nil, sha: "c1" })
      end
    end

    describe "#commit_tree_children" do
      it "walks tree objects and lists only direct children" do
        stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/abc")
          .to_return(status: 200, headers: json, body: { sha: "abc", commit: { tree: { sha: "root-tree" } } }.to_json)
        stub_request(:get, "https://api.github.com/repos/acme/widgets/git/trees/root-tree")
          .to_return(status: 200, headers: json, body: { truncated: false, tree: [ { path: "lib", type: "tree", mode: "040000", sha: "lib-tree" } ] }.to_json)
        stub_request(:get, "https://api.github.com/repos/acme/widgets/git/trees/lib-tree")
          .to_return(status: 200, headers: json, body: { truncated: false, tree: [
            { path: "tasks", type: "tree", mode: "040000", sha: "tasks-tree" },
            { path: "a.rb", type: "blob", mode: "100644", size: 12, sha: "blob" }
          ] }.to_json)

        result = client.commit_tree_children("acme/widgets", "abc", "lib")

        expect(result[:entries]).to contain_exactly(
          include(path: "lib/tasks", type: "tree"),
          include(path: "lib/a.rb", type: "blob", size: 12)
        )
      end
    end

    describe "#compare_file_changes" do
      it "keeps the previous path of renames and raises for unknown revisions" do
        stub_request(:get, %r{https://api.github.com/repos/acme/widgets/compare/base\.\.\.head(\?|\z)})
          .to_return(status: 200, headers: json, body: {
            files: [ { filename: "new.rb", previous_filename: "old.rb", status: "renamed", additions: 1, deletions: 0 } ]
          }.to_json)
        stub_request(:get, %r{https://api.github.com/repos/acme/widgets/compare/base\.\.\.gone(\?|\z)})
          .to_return(status: 404, headers: json, body: { message: "Not Found" }.to_json)

        result = client.compare_file_changes("acme/widgets", "base", "head")

        expect(result).to eq(files: [ { path: "new.rb", previous_path: "old.rb", status: "renamed", additions: 1, deletions: 0, patch: nil } ], truncated: false)
        expect { client.compare_file_changes("acme/widgets", "base", "gone") }.to raise_error(Octokit::NotFound)
      end
    end
  end

  describe "#commit_tree_sha" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "returns the tree SHA for a commit ref" do
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/commits/syrus/reconcile")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            sha: "commit-sha",
            commit: {
              tree: { sha: "tree-sha" }
            }
          }.to_json
        )

      expect(client.commit_tree_sha("acme/widgets", "syrus/reconcile")).to eq("tree-sha")
      expect(stub).to have_been_requested
    end
  end

  describe "#list_tags" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "returns tag names and commit SHAs" do
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/tags")
        .with(query: hash_including("per_page" => "100"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { name: "staging", commit: { sha: "stage-sha" } },
            { name: "deploy-prod-20260730", commit: { sha: "prod-sha" } }
          ].to_json
        )

      expect(client.list_tags("acme/widgets")).to eq([
        { name: "staging", sha: "stage-sha" },
        { name: "deploy-prod-20260730", sha: "prod-sha" }
      ])
      expect(stub).to have_been_requested
    end

    it "filters by glob or plain prefix pattern" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/tags")
        .with(query: hash_including("per_page" => "100"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { name: "deploy-prod-20260730", commit: { sha: "prod-sha" } },
            { name: "deploy-canary-20260730", commit: { sha: "canary-sha" } },
            { name: "release", commit: { sha: "release-sha" } }
          ].to_json
        )

      expect(client.list_tags("acme/widgets", pattern: "deploy-prod-*")).to eq([
        { name: "deploy-prod-20260730", sha: "prod-sha" }
      ])
      expect(client.list_tags("acme/widgets", pattern: "deploy-")).to eq([
        { name: "deploy-prod-20260730", sha: "prod-sha" },
        { name: "deploy-canary-20260730", sha: "canary-sha" }
      ])
    end
  end

  describe "#compare_commits" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "includes GitHub's compare status while preserving commit metadata" do
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...staging")
        .with(query: hash_including("per_page" => "100"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            status: "ahead",
            merge_base_commit: { sha: "base-sha" },
            commits: [
              {
                sha: "commitsha123",
                commit: {
                  message: "Deploy app\n\nBody",
                  committer: { date: "2026-07-30T18:00:00Z" }
                }
              }
            ]
          }.to_json
        )

      result = client.compare_commits("acme/widgets", "base-sha", "staging")

      expect(result[:status]).to eq("ahead")
      expect(result[:merge_base_sha]).to eq("base-sha")
      expect(result[:commits].first).to include(
        sha: "commitsha123",
        short_sha: "commits",
        message: "Deploy app"
      )
      expect(stub).to have_been_requested
    end

    it "reverses GitHub's oldest-first compare order into newest-first" do
      # GitHub's REST API documents (and returns) the "commits" array in
      # chronological order: oldest (closest to base) first, newest
      # (closest to head) last — equivalent to `git log --reverse
      # base..head`, not `git log base..head`. This method's own doc
      # comment claims the opposite ("newest-first") for its *return*
      # value; assert the actual observed behavior instead of trusting
      # that comment, since the two are easy to get backwards.
      stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...staging")
        .with(query: hash_including("per_page" => "100"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            status: "ahead",
            merge_base_commit: { sha: "base-sha" },
            commits: [
              { sha: "older-sha", commit: { message: "Older commit", committer: { date: "2026-07-30T18:00:00Z" } } },
              { sha: "newer-sha", commit: { message: "Newer commit", committer: { date: "2026-07-30T19:00:00Z" } } }
            ]
          }.to_json
        )

      result = client.compare_commits("acme/widgets", "base-sha", "staging")

      expect(result[:commits].map { |c| c[:sha] }).to eq(%w[newer-sha older-sha])
    end

    it "flags a comparison GitHub truncated at 250 commits" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...staging")
        .with(query: hash_including("per_page" => "100"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            status: "ahead",
            total_commits: 400,
            merge_base_commit: { sha: "base-sha" },
            commits: [ { sha: "commitsha123", commit: { message: "Deploy app", committer: { date: "2026-07-30T18:00:00Z" } } } ]
          }.to_json
        )

      result = client.compare_commits("acme/widgets", "base-sha", "staging")

      expect(result[:truncated]).to be(true)
    end

    it "does not flag a comparison as truncated when total_commits matches what came back" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...staging")
        .with(query: hash_including("per_page" => "100"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            status: "ahead",
            total_commits: 1,
            merge_base_commit: { sha: "base-sha" },
            commits: [ { sha: "commitsha123", commit: { message: "Deploy app", committer: { date: "2026-07-30T18:00:00Z" } } } ]
          }.to_json
        )

      result = client.compare_commits("acme/widgets", "base-sha", "staging")

      expect(result[:truncated]).to be(false)
    end

    it "raises Octokit::NotFound when either revision is unknown" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...gone")
        .with(query: hash_including("per_page" => "100"))
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)

      expect { client.compare_commits("acme/widgets", "base-sha", "gone") }.to raise_error(Octokit::NotFound)
    end
  end

  describe "#commits_for" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "reads a bounded history directly from an orphan-capable ref" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/commits")
        .with(query: { "per_page" => "2", "sha" => "coworkers/maya" })
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { sha: "new", commit: { message: "Newest\n\nBody", committer: { date: "2026-10-29T12:00:00Z" } } },
            { sha: "old", commit: { message: "Seed", committer: { date: "2026-10-28T12:00:00Z" } } }
          ].to_json
        )

      expect(client.commits_for("acme/widgets", "coworkers/maya", limit: 2)).to eq([
        { sha: "new", message: "Newest", date: Time.zone.parse("2026-10-29T12:00:00Z") },
        { sha: "old", message: "Seed", date: Time.zone.parse("2026-10-28T12:00:00Z") }
      ])
    end
  end

  describe "#compare_divergence" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "returns numeric ahead/behind counts from the compare summary alone" do
      stub = stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...staging")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { status: "diverged", ahead_by: 3, behind_by: 1, merge_base_commit: { sha: "base-sha" }, commits: [] }.to_json
        )

      result = client.compare_divergence("acme/widgets", "base-sha", "staging")

      expect(result).to eq(ahead: 3, behind: 1)
      expect(stub).to have_been_requested
    end

    it "raises Octokit::NotFound when a ref is unknown" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/base-sha...gone")
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)

      expect { client.compare_divergence("acme/widgets", "base-sha", "gone") }.to raise_error(Octokit::NotFound)
    end
  end

  describe "#merge_pull_request" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "sends a string commit_message instead of nil" do
      stub = stub_request(:put, "https://api.github.com/repos/acme/widgets/pulls/7/merge")
        .with(body: {
          "commit_message" => "",
          "commit_title" => "Merge acme/widgets#7 via Syrus",
          "merge_method" => "rebase"
        })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { merged: true }.to_json)

      result = client.merge_pull_request(
        "acme/widgets",
        7,
        commit_title: "Merge acme/widgets#7 via Syrus",
        merge_method: "rebase"
      )

      expect(result.merged).to be true
      expect(stub).to have_been_requested
    end
  end

  describe "#update_pull_request_base" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "retargets the PR base branch" do
      stub = stub_request(:patch, "https://api.github.com/repos/acme/widgets/pulls/7")
        .with(body: { "base" => "main" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { number: 7, base: { ref: "main" } }.to_json)

      result = client.update_pull_request_base("acme/widgets", 7, base: "main")

      expect(result.number).to eq(7)
      expect(stub).to have_been_requested
    end
  end

  describe "#fetch_issue", :vcr do
    it "returns the issue title + body for prompt construction",
       vcr: { cassette_name: "github_client/fetch_issue" } do
      issue = GithubClient.for(repository: repository, user: user).fetch_issue("acme/widgets", 42)
      expect(issue.number).to eq(42)
      expect(issue.title).to eq("Add greeting helper")
      expect(issue.body).to match(/greeting helper/)
    end
  end

  describe "#add_issue_comment" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    it "prepends on-behalf-of attribution when a user triggered the comment" do
      user.update!(github_handle: "ada")
      stub = stub_request(:post, "https://api.github.com/repos/acme/widgets/issues/42/comments")
        .with do |request|
          JSON.parse(request.body) == {
            "body" => "<!-- syrus-relayed-comment -->\nSyrus on behalf of @ada\n\nLooks good."
          }
        end
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { id: 1, body: "ok" }.to_json)

      client.add_issue_comment("acme/widgets", 42, "Looks good.", on_behalf_of: user)

      expect(stub).to have_been_requested
    end

    it "does not add attribution for autonomous comments" do
      stub = stub_request(:post, "https://api.github.com/repos/acme/widgets/issues/42/comments")
        .with(body: { body: "Lifecycle update." }.to_json)
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { id: 1, body: "ok" }.to_json)

      client.add_issue_comment("acme/widgets", 42, "Lifecycle update.")

      expect(stub).to have_been_requested
    end
  end

  describe "#linked_open_pr_for_issue" do
    let(:client) { GithubClient.for(repository: repository, user: user) }

    def stub_graphql(response_body)
      stub_request(:post, "https://api.github.com/graphql")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: response_body.to_json)
    end

    it "returns {number, url} for the first OPEN linked PR" do
      stub_graphql(data: { repository: { issue: { closedByPullRequestsReferences: { nodes: [
        { number: 7, url: "https://github.com/acme/widgets/pull/7", state: "OPEN" }
      ] } } } })

      result = client.linked_open_pr_for_issue("acme/widgets", 42)
      expect(result).to eq(number: 7, url: "https://github.com/acme/widgets/pull/7")
    end

    it "returns nil when there are no linked PRs" do
      stub_graphql(data: { repository: { issue: { closedByPullRequestsReferences: { nodes: [] } } } })
      expect(client.linked_open_pr_for_issue("acme/widgets", 42)).to be_nil
    end

    it "returns nil when the issue path resolves to nil (e.g. issue deleted between calls)" do
      stub_graphql(data: { repository: { issue: nil } })
      expect(client.linked_open_pr_for_issue("acme/widgets", 42)).to be_nil
    end

    it "skips non-OPEN states defensively (in case the API returns one despite includeClosedPrs:false)" do
      stub_graphql(data: { repository: { issue: { closedByPullRequestsReferences: { nodes: [
        { number: 5, url: "https://github.com/acme/widgets/pull/5", state: "CLOSED" }
      ] } } } })

      expect(client.linked_open_pr_for_issue("acme/widgets", 42)).to be_nil
    end

    it "sends the right GraphQL query (variables include owner/name/number)" do
      stub = stub_request(:post, "https://api.github.com/graphql")
        .with(body: hash_including("variables" => { "owner" => "acme", "name" => "widgets", "number" => 42 }))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { data: { repository: { issue: { closedByPullRequestsReferences: { nodes: [] } } } } }.to_json)

      client.linked_open_pr_for_issue("acme/widgets", 42)
      expect(stub).to have_been_requested
    end
  end

  describe "#workspace_files" do
    it "fetches all blobs and path histories in one GraphQL request" do
      client = GithubClient.for(repository: repository, user: user)
      request = stub_request(:post, "https://api.github.com/graphql")
        .with(body: hash_including("variables" => hash_including("expression0" => "#{'a' * 40}:a.md", "path0" => "a.md")))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: { repository: {
          blob0: { byteSize: 5, isBinary: false, isTruncated: false, oid: "blob", text: "hello" },
          revision: { history0: { nodes: [ { authoredDate: "2026-01-02T03:04:05Z" } ] } }
        } } }.to_json)

      result = client.workspace_files("acme/widgets", "a" * 40, [ "a.md" ], include_last_modified: true)

      expect(result.dig("a.md", :blob, :text)).to eq("hello")
      expect(result.dig("a.md", :authored_at)).to eq("2026-01-02T03:04:05Z")
      expect(request).to have_been_requested.once
    end

    it "omits commit history when only content is requested" do
      client = GithubClient.for(repository: repository, user: user)
      request = stub_request(:post, "https://api.github.com/graphql")
        .with { |call| !JSON.parse(call.body).fetch("query").include?("history(") }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: { repository: {
          blob0: { byteSize: 5, isBinary: false, isTruncated: false, oid: "blob", text: "hello" }
        } } }.to_json)

      expect(client.workspace_files("acme/widgets", "a" * 40, [ "a.md" ], include_last_modified: false).dig("a.md", :blob, :text)).to eq("hello")
      expect(request).to have_been_requested.once
    end
  end

  describe "#accessible_owners" do
    let(:client) { GithubClient.for_user(user) }

    before do
      stub_request(:get, "https://api.github.com/user")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { login: "john" }.to_json)
      stub_request(:get, "https://api.github.com/user/orgs")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: [ { login: "org-b" }, { login: "org-a" } ].to_json)
    end

    it "returns the authenticated user's login and sorted org logins" do
      result = client.accessible_owners
      expect(result[:user]).to eq("john")
      expect(result[:orgs]).to eq(%w[org-a org-b])
    end
  end

  describe "#authenticated_login" do
    let(:client) { GithubClient.for_user(user) }

    it "returns just the authenticated credential's own login" do
      stub_request(:get, "https://api.github.com/user")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { login: "john" }.to_json)

      expect(client.authenticated_login).to eq("john")
    end

    it "raises on rate limiting instead of swallowing it" do
      stub_request(:get, "https://api.github.com/user")
        .to_return(status: 403, headers: { "Content-Type" => "application/json", "x-ratelimit-remaining" => "0" },
                   body: { message: "API rate limit exceeded" }.to_json)

      expect { client.authenticated_login }.to raise_error(Octokit::TooManyRequests)
    end
  end

  describe "#create_issue" do
    let(:client) { GithubClient.for_user(user) }

    it "creates an issue with labels" do
      stub = stub_request(:post, "https://api.github.com/repos/acme/widgets/issues")
        .with(body: hash_including("title" => "New work", "body" => "Do it.", "labels" => %w[bug syrus]))
        .to_return(status: 201, headers: { "Content-Type" => "application/json" },
                   body: { number: 77, title: "New work" }.to_json)

      issue = client.create_issue("acme/widgets", title: "New work", body: "Do it.", labels: %w[bug syrus])

      expect(issue.number).to eq(77)
      expect(stub).to have_been_requested
    end
  end

  describe "#owner_repos" do
    let(:client) { GithubClient.for_user(user) }

    it "fetches the authenticated user's own repos when owner_type is 'user'" do
      stub_request(:get, "https://api.github.com/user/repos")
        .with(query: hash_including("type" => "owner"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: [ { name: "repo-b" }, { name: "repo-a" } ].to_json)

      result = client.owner_repos("john", owner_type: "user")
      expect(result).to eq([
        { name: "repo-a", github_repository_id: nil, github_owner_id: nil, fork: false, parent_full_name: nil, parent_default_branch: nil },
        { name: "repo-b", github_repository_id: nil, github_owner_id: nil, fork: false, parent_full_name: nil, parent_default_branch: nil }
      ])
    end

    it "fetches org repos when owner_type is 'org'" do
      stub_request(:get, "https://api.github.com/orgs/my-org/repos")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: [ { name: "z-repo" }, { name: "a-repo" } ].to_json)

      result = client.owner_repos("my-org", owner_type: "org")
      expect(result).to eq([
        { name: "a-repo", github_repository_id: nil, github_owner_id: nil, fork: false, parent_full_name: nil, parent_default_branch: nil },
        { name: "z-repo", github_repository_id: nil, github_owner_id: nil, fork: false, parent_full_name: nil, parent_default_branch: nil }
      ])
    end

    it "reports fork parent metadata already included in the list response without an extra call" do
      stub_request(:get, "https://api.github.com/user/repos")
        .with(query: hash_including("type" => "owner"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [
          {
            name: "syrus", full_name: "skadauke/syrus", fork: true,
            owner: { login: "skadauke" },
            parent: { full_name: "tkadauke/syrus", default_branch: "main" }
          }
        ].to_json)

      result = client.owner_repos("skadauke", owner_type: "user")

      expect(result).to eq([
        { name: "syrus", github_repository_id: nil, github_owner_id: nil, fork: true,
          parent_full_name: "tkadauke/syrus", parent_default_branch: "main" }
      ])
    end

    it "fetches the individual repo for fork parent metadata only when the list response omits it, and only for forks" do
      stub_request(:get, "https://api.github.com/user/repos")
        .with(query: hash_including("type" => "owner"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [
          { name: "syrus", full_name: "skadauke/syrus", fork: true, owner: { login: "skadauke" } },
          { name: "other-repo", full_name: "skadauke/other-repo", fork: false, owner: { login: "skadauke" } }
        ].to_json)
      fork_stub = stub_request(:get, "https://api.github.com/repos/skadauke/syrus")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { full_name: "skadauke/syrus", parent: { full_name: "tkadauke/syrus", default_branch: "main" } }.to_json)

      result = client.owner_repos("skadauke", owner_type: "user")

      expect(result).to contain_exactly(
        { name: "syrus", github_repository_id: nil, github_owner_id: nil, fork: true,
          parent_full_name: "tkadauke/syrus", parent_default_branch: "main" },
        { name: "other-repo", github_repository_id: nil, github_owner_id: nil, fork: false,
          parent_full_name: nil, parent_default_branch: nil }
      )
      expect(fork_stub).to have_been_requested
      expect(a_request(:get, "https://api.github.com/repos/skadauke/other-repo")).not_to have_been_made
    end

    it "degrades gracefully when the fork parent lookup fails, without failing the whole list" do
      stub_request(:get, "https://api.github.com/user/repos")
        .with(query: hash_including("type" => "owner"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [
          { name: "syrus", full_name: "skadauke/syrus", fork: true, owner: { login: "skadauke" } }
        ].to_json)
      stub_request(:get, "https://api.github.com/repos/skadauke/syrus")
        .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)

      result = client.owner_repos("skadauke", owner_type: "user")

      expect(result).to eq([
        { name: "syrus", github_repository_id: nil, github_owner_id: nil, fork: true, parent_full_name: nil, parent_default_branch: nil }
      ])
    end
  end

  describe "#collaborator_permissions" do
    let(:client) { GithubClient.for_user(user) }

    it "maps GitHub's permissions hash down to read/write/admin tiers" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/collaborators")
        .with(query: hash_including({}))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [
          { login: "admin-dev", permissions: { pull: true, triage: true, push: true, maintain: true, admin: true } },
          { login: "push-dev", permissions: { pull: true, triage: true, push: true, maintain: false, admin: false } },
          { login: "maintain-dev", permissions: { pull: true, triage: true, push: false, maintain: true, admin: false } },
          { login: "triage-dev", permissions: { pull: true, triage: true, push: false, maintain: false, admin: false } },
          { login: "pull-dev", permissions: { pull: true, triage: false, push: false, maintain: false, admin: false } }
        ].to_json)

      result = client.collaborator_permissions("acme/widgets")

      expect(result).to eq([
        { login: "admin-dev", permission: "admin" },
        { login: "push-dev", permission: "write" },
        { login: "maintain-dev", permission: "write" },
        { login: "triage-dev", permission: "read" },
        { login: "pull-dev", permission: "read" }
      ])
    end
  end

  describe "rate limit tracking" do
    let(:client) { GithubClient.for_user(user) }
    let(:reset_epoch) { 1_714_944_000 }
    let(:rate_limit_headers) do
      {
        "x-ratelimit-remaining" => "4221",
        "x-ratelimit-limit"     => "5000",
        "x-ratelimit-reset"     => reset_epoch.to_s,
        "x-ratelimit-resource"  => "core"
      }
    end

    def stub_user_endpoint(status: 200, extra_headers: {})
      stub_request(:get, "https://api.github.com/user")
        .to_return(
          status: status,
          headers: { "Content-Type" => "application/json" }.merge(rate_limit_headers).merge(extra_headers),
          body: status == 200 ? { login: "john" }.to_json : { message: "API rate limit exceeded" }.to_json
        )
    end

    def stub_orgs_endpoint
      stub_request(:get, "https://api.github.com/user/orgs")
        .with(query: hash_including({}))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" }.merge(rate_limit_headers),
          body: [].to_json
        )
    end

    it "persists rate limit columns after a successful API call" do
      stub_user_endpoint
      stub_orgs_endpoint

      observed_at = Time.current.change(usec: 0)
      travel_to(observed_at) { client.accessible_owners }

      user.reload
      expect(user.gh_rate_limit_remaining).to eq(4221)
      expect(user.gh_rate_limit_limit).to eq(5000)
      expect(user.gh_rate_limit_resource).to eq("core")
      expect(user.gh_rate_limit_reset_at).to be_within(1.second).of(Time.at(reset_epoch))
      expect(user.gh_rate_limit_observed_at).to eq(observed_at)
    end

    # Regression: the snapshot was an UPDATE on the user's row issued inside
    # whatever transaction the GitHub call happened in, so a long transaction
    # that called GitHub held that row until it committed. Every broadcast
    # bumps a counter on the same row, and on an instance where one user owns
    # nearly all the work they all queued behind it and timed out after 50s.
    it "writes the snapshot only after the surrounding transaction commits" do
      stub_user_endpoint
      stub_orgs_endpoint

      inside = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        client.accessible_owners
        inside = User.where(id: user.id).pick(:gh_rate_limit_remaining)
      end

      expect(inside).to be_nil
      expect(user.reload.gh_rate_limit_remaining).to eq(4221)
    end

    it "persists rate limit columns and writes a kind=rate_limited JobLog on TooManyRequests" do
      run = Factories.run
      Thread.current[:syrus_current_run] = run

      stub_user_endpoint(status: 403, extra_headers: { "x-ratelimit-remaining" => "0" })

      expect { client.accessible_owners }.to raise_error(Octokit::TooManyRequests)

      user.reload
      expect(user.gh_rate_limit_remaining).to eq(0)

      log = run.reload.job_logs.last
      expect(log).to be_present
      expect(log.kind).to eq("rate_limited")
      expect(log.chunk).to include("rate-limited")
      expect(log.chunk).to include("core")
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "persists rate limit columns but skips JobLog when no run context is set" do
      Thread.current[:syrus_current_run] = nil
      run = Factories.run

      stub_user_endpoint(status: 403, extra_headers: { "x-ratelimit-remaining" => "0" })

      expect { client.accessible_owners }.to raise_error(Octokit::TooManyRequests)

      user.reload
      expect(user.gh_rate_limit_remaining).to eq(0)
      expect(JobLog.where(kind: "rate_limited").count).to eq(0)
    end

    it "does not block the credential for a permission 403 without rate-limit headers" do
      stub_request(:get, "https://api.github.com/user")
        .to_return(
          status: 403,
          headers: { "Content-Type" => "application/json" },
          body: { message: "Resource not accessible by personal access token" }.to_json
        )

      expect { client.accessible_owners }.to raise_error(Octokit::Forbidden)

      expect(user.reload).not_to be_gh_api_blocked
      expect(user.gh_rate_limit_remaining).to be_nil
    end

    # Regression: every GH API call used to UPDATE the user row, racing
    # background pollers against the request-thread credentials update
    # and tripping innodb_lock_wait_timeout in prod. The persister now
    # coalesces — skip the write when the remaining count hasn't moved
    # and we updated recently. Use distinct issue URLs to avoid cached responses.
    describe "rate limit write coalescing" do
      def observe_remaining(api, remaining, issue: 1)
        stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/#{issue}")
          .to_return(headers: rate_limit_headers.merge("Content-Type" => "application/json", "x-ratelimit-remaining" => remaining.to_s),
                     body: { number: issue }.to_json)
        expect(api.fetch_issue("acme/widgets", issue).number).to eq(issue)
      end

      it "skips the row write when the remaining count is unchanged and observed_at is recent" do
        observe_remaining(client, 4221)
        user.reload
        first_observed_at = user.gh_rate_limit_observed_at
        expect(first_observed_at).to be_present

        travel 1.second do
          observe_remaining(client, 4221, issue: 2)
        end

        expect(user.reload.gh_rate_limit_observed_at).to eq(first_observed_at)
      end

      it "skips healthy remaining-count movement within the coalesce window" do
        observe_remaining(client, 4221)
        user.reload
        first_observed_at = user.gh_rate_limit_observed_at
        expect(first_observed_at).to be_present

        travel 1.second do
          observe_remaining(client, 4200, issue: 2)
        end

        user.reload
        expect(user.gh_rate_limit_remaining).to eq(4221)
        expect(user.gh_rate_limit_observed_at).to eq(first_observed_at)
      end

      it "skips healthy writes from stale client instances when the database row is fresh" do
        stale_client = described_class.for_user(User.find(user.id))
        observe_remaining(client, 4221)
        user.reload
        first_observed_at = user.gh_rate_limit_observed_at
        expect(first_observed_at).to be_present

        travel 1.second do
          observe_remaining(stale_client, 4200, issue: 2)
        end

        user.reload
        expect(user.gh_rate_limit_remaining).to eq(4221)
        expect(user.gh_rate_limit_observed_at).to eq(first_observed_at)
      end

      it "writes immediately when the remaining count reaches zero" do
        observe_remaining(client, 4221)

        travel 1.second do
          observe_remaining(client, 0, issue: 2)
        end

        expect(user.reload.gh_rate_limit_remaining).to eq(0)
      end

      it "writes again after the coalesce window even when remaining is unchanged" do
        observe_remaining(client, 4221)
        user.reload
        first_observed_at = user.gh_rate_limit_observed_at
        expect(first_observed_at).to be_present

        travel (described_class::RATE_LIMIT_PERSIST_COALESCE + 1.second) do
          observe_remaining(client, 4221, issue: 2)
        end

        expect(user.reload.gh_rate_limit_observed_at).to be > first_observed_at
      end
    end
  end

  describe "triage listings" do
    let(:client) { GithubClient.for_user(user) }

    it "fetches only one page of issues before applying the limit" do
      first_page = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues")
        .with(query: { "per_page" => "2", "state" => "open" })
        .to_return(
          status: 200,
          headers: {
            "Content-Type" => "application/json",
            "Link" => '<https://api.github.com/repos/acme/widgets/issues?page=2&per_page=2&state=open>; rel="next"'
          },
          body: [
            { number: 1, title: "Issue" },
            { number: 2, title: "PR", pull_request: { url: "https://api.github.com/repos/acme/widgets/pulls/2" } }
          ].to_json
        )
      second_page = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues")
        .with(query: { "page" => "2", "per_page" => "2", "state" => "open" })

      issues = client.list_issues_for_triage("acme/widgets", limit: 2)

      expect(issues.map(&:number)).to eq([ 1 ])
      expect(first_page).to have_been_requested.once
      expect(second_page).not_to have_been_requested
    end

    it "fetches only one pull request listing page when the requested state needs no scan" do
      first_page = stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
        .with(query: { "page" => "1", "per_page" => "2", "state" => "open" })
        .to_return(
          status: 200,
          headers: {
            "Content-Type" => "application/json",
            "Link" => '<https://api.github.com/repos/acme/widgets/pulls?page=2&per_page=2&state=open>; rel="next"'
          },
          body: [ { number: 1 }, { number: 2 } ].to_json
        )
      second_page = stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
        .with(query: { "page" => "2", "per_page" => "2", "state" => "open" })
      [ 1, 2 ].each do |number|
        stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/#{number}")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { number: number }.to_json)
      end

      pulls = client.list_pull_requests_for_triage("acme/widgets", limit: 2)

      expect(pulls.map(&:number)).to eq([ 1, 2 ])
      expect(first_page).to have_been_requested.once
      expect(second_page).not_to have_been_requested
    end

    it "pages closed pull requests only until it finds the requested merged results" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
        .with(query: { "page" => "1", "per_page" => "2", "state" => "closed" })
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { number: 1, merged_at: "2026-10-01T00:00:00Z" }, { number: 2, merged_at: nil } ].to_json
        )
      stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls")
        .with(query: { "page" => "2", "per_page" => "2", "state" => "closed" })
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { number: 3, merged_at: "2026-10-02T00:00:00Z" },
            { number: 4, merged_at: "2026-10-03T00:00:00Z" }
          ].to_json
        )

      pulls = client.list_merged_pull_requests_for_triage("acme/widgets", limit: 2)

      expect(pulls.map(&:number)).to eq([ 1, 3 ])
      expect(a_request(:get, %r{api\.github\.com/repos/acme/widgets/pulls/\d+})).not_to have_been_made
    end
  end

  describe "#delete_branch" do
    let(:client) { GithubClient.for_user(user) }
    let(:delete_url) { "https://api.github.com/repos/acme/widgets/git/refs/heads/syrus/issue-42-1" }

    it "calls the GitHub delete ref API for the branch" do
      stub = stub_request(:delete, delete_url).to_return(status: 204, body: "")
      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(true)
      expect(stub).to have_been_requested
    end

    it "suppresses a protected-branch 422 and logs a warning" do
      stub_request(:delete, delete_url).to_return(
        status: 422,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Reference cannot be deleted" }.to_json
      )
      stub_request(:get, delete_url).to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { ref: "refs/heads/x", object: { sha: "abc" } }.to_json)
      allow(Rails.logger).to receive(:warn).and_call_original
      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(false)
      expect(Rails.logger).to have_received(:warn).with(include("syrus/issue-42-1", "Reference cannot be deleted")).at_least(:once)
    end

    it "does not treat a 422 whose message says the reference is missing as deleted while the ref still exists" do
      stub_request(:delete, delete_url).to_return(
        status: 422,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Reference does not exist" }.to_json
      )
      stub_request(:get, delete_url).to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { ref: "refs/heads/x", object: { sha: "abc" } }.to_json)
      allow(Rails.logger).to receive(:warn)

      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(false)
    end

    it "treats a 422 as already deleted when reading the ref confirms it is absent" do
      stub_request(:delete, delete_url).to_return(
        status: 422,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Validation Failed" }.to_json
      )
      stub_request(:get, delete_url).to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)
      allow(Rails.logger).to receive(:info)
      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(true)
      expect(Rails.logger).to have_received(:info).with(include("acme/widgets", "syrus/issue-42-1")).at_least(:once)
    end

    it "treats 404 NotFound as already deleted" do
      stub_request(:delete, delete_url).to_return(
        status: 404,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Not Found" }.to_json
      )
      allow(Rails.logger).to receive(:info)
      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(true)
      expect(Rails.logger).to have_received(:info).with(include("acme/widgets", "syrus/issue-42-1")).at_least(:once)
    end

    it "retries transient GitHub server errors and succeeds when a later delete works" do
      stub = stub_request(:delete, delete_url)
             .to_return(
               { status: 504, headers: { "Content-Type" => "application/json" }, body: { message: "Gateway Timeout" }.to_json },
               { status: 204, body: "" }
             )
      allow(Rails.logger).to receive(:warn)

      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(true)
      expect(stub).to have_been_requested.twice
      expect(Rails.logger).to have_received(:warn).with(include("syrus/issue-42-1", "Gateway Timeout")).at_least(:once)
    end

    it "suppresses transient GitHub server errors after bounded retries" do
      stub = stub_request(:delete, delete_url).to_return(
        status: 504,
        headers: { "Content-Type" => "application/json" },
        body: { message: "Gateway Timeout" }.to_json
      )
      allow(Rails.logger).to receive(:warn)

      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(false)
      expect(stub).to have_been_requested.times(1 + described_class::DELETE_BRANCH_TRANSIENT_RETRY_DELAYS.length)
      expect(Rails.logger).to have_received(:warn).with(/after transient GitHub failures/)
    end

    it "suppresses TooManyRequests and logs a warning" do
      stub_request(:delete, delete_url).to_return(
        status: 403,
        headers: { "Content-Type" => "application/json", "x-ratelimit-remaining" => "0" },
        body: { message: "API rate limit exceeded" }.to_json
      )
      allow(Rails.logger).to receive(:warn).and_call_original
      expect(client.delete_branch("acme/widgets", "syrus/issue-42-1")).to be(false)
      expect(Rails.logger).to have_received(:warn).with(include("syrus/issue-42-1", "API rate limit exceeded")).at_least(:once)
    end
  end

  describe "#head_ahead_of_base?" do
    let(:client) { GithubClient.for_user(user) }

    it "reports whether GitHub sees the head ahead of the base" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/main...acme:topic")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { ahead_by: 0, behind_by: 1 }.to_json)

      expect(client.head_ahead_of_base?("acme/widgets", "main", "acme:topic")).to be(false)
    end
  end

  describe "#collaborator_permission_level" do
    let(:client) { GithubClient.for_user(user) }
    let(:url) { "https://api.github.com/repos/acme/widgets/collaborators/octocat/permission" }

    it "returns the permission GitHub reports" do
      stub_request(:get, url).to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { permission: "write", user: { login: "octocat" } }.to_json)

      expect(client.collaborator_permission_level("acme/widgets", "octocat")).to eq("write")
    end

    it "returns none for a login GitHub does not know as a collaborator" do
      stub_request(:get, url).to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: { message: "Not Found" }.to_json)

      expect(client.collaborator_permission_level("acme/widgets", "octocat")).to eq("none")
    end
  end

  describe "connection failures" do
    let(:client) { GithubClient.for_user(user) }

    it "marks a Faraday connection error raised by a GitHub call, keeping its class" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42").to_raise(Faraday::ConnectionFailed.new("Connection refused"))

      expect { client.fetch_issue("acme/widgets", 42) }.to raise_error(Faraday::ConnectionFailed) { |e|
        expect(e).to be_a(GithubClient::GithubConnectionFailure)
      }
    end
  end

  describe "secondary rate limit detection" do
    let(:client) { GithubClient.for_user(user) }

    it "treats a 403 with Retry-After as rate limited even when its message says nothing about limits" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42").to_return(
        status: 403, headers: { "Content-Type" => "application/json", "Retry-After" => "60" }, body: { message: "Slow down" }.to_json
      )

      expect { client.fetch_issue("acme/widgets", 42) }.to raise_error(Octokit::Forbidden)
      expect(user.reload).to be_gh_api_blocked
    end

    it "does not treat a plain permission 403 as rate limited" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/issues/42").to_return(
        status: 403, headers: { "Content-Type" => "application/json" }, body: { message: "Resource not accessible by personal access token" }.to_json
      )

      expect { client.fetch_issue("acme/widgets", 42) }.to raise_error(Octokit::Forbidden)
      expect(user.reload).not_to be_gh_api_blocked
    end
  end

  describe "#upload_issue_asset" do
    let(:client) { GithubClient.for_user(user) }
    let(:url) { "https://api.github.com/repos/acme/widgets" }
    let(:headers) { { "Content-Type" => "application/json" } }
    let(:contents_url) { %r{/repos/acme/widgets/contents/bug-report-attachments/[^/]+/[^/]+\z} }

    def stub_branch_exists
      stub_request(:get, "#{url}/git/refs/heads/bug-report-media")
        .to_return(headers: headers, body: { object: { sha: "abc123sha" } }.to_json)
    end

    def stub_branch_missing
      stub_request(:get, "#{url}/git/refs/heads/bug-report-media").to_return(status: 404)
      stub_request(:get, url).to_return(headers: headers, body: { default_branch: "main" }.to_json)
      stub_request(:get, "#{url}/git/refs/heads/main").to_return(headers: headers, body: { object: { sha: "abc123sha" } }.to_json)
      stub_request(:post, "#{url}/git/refs").with(body: hash_including(ref: "refs/heads/bug-report-media", sha: "abc123sha"))
        .to_return(status: 201, headers: headers, body: "{}")
    end

    def stub_create_contents(status: 201)
      stub_request(:put, contents_url).with(body: hash_including(branch: "bug-report-media"))
        .to_return(status: status, headers: headers, body: "{}")
    end

    it "returns a raw.githubusercontent.com URL when the branch already exists" do
      stub_branch_exists
      stub_create_contents

      result = client.upload_issue_asset(
        "acme/widgets",
        io: StringIO.new("\x89PNG\r\n\x1A\nfakedata"),
        content_type: "image/png",
        filename: "screenshot.png"
      )

      expect(result).to match(%r{\Ahttps://raw\.githubusercontent\.com/acme/widgets/bug-report-media/bug-report-attachments/[0-9a-f-]+/screenshot\.png\z})
    end

    it "passes raw binary content to create_contents without base64 encoding" do
      stub_branch_exists
      binary_data = "\x89PNG\r\n\x1A\nfakedata"
      stub_create_contents

      client.upload_issue_asset(
        "acme/widgets",
        io: StringIO.new(binary_data),
        content_type: "image/png",
        filename: "screenshot.png"
      )

      expect(WebMock).to have_requested(:put, contents_url).with(body: hash_including(content: Base64.strict_encode64(binary_data)))
    end

    it "creates the branch when it does not exist, then writes the file" do
      create_branch = stub_branch_missing
      stub_create_contents

      result = client.upload_issue_asset(
        "acme/widgets",
        io: StringIO.new("data"),
        content_type: "image/pdf",
        filename: "report.pdf"
      )

      expect(create_branch).to have_been_requested
      expect(result).to match(%r{\Ahttps://raw\.githubusercontent\.com/acme/widgets/bug-report-media/bug-report-attachments/[0-9a-f-]+/report\.pdf\z})
    end

    it "returns nil and logs a warning when create_contents raises" do
      stub_branch_exists
      stub_create_contents(status: 500)

      allow(Rails.logger).to receive(:warn).and_call_original

      result = client.upload_issue_asset(
        "acme/widgets",
        io: StringIO.new("data"),
        content_type: "image/png",
        filename: "shot.png"
      )

      expect(result).to be_nil
      expect(Rails.logger).to have_received(:warn).with(include("acme/widgets/shot.png")).at_least(:once)
    end

    it "rewinds the io before reading to handle already-read streams" do
      io = StringIO.new("already read content")
      io.read
      stub_branch_exists
      stub_create_contents

      result = client.upload_issue_asset(
        "acme/widgets",
        io: io,
        content_type: "image/png",
        filename: "shot.png"
      )

      expect(WebMock).to have_requested(:put, contents_url).with(body: hash_including(content: Base64.strict_encode64(io.string)))
      expect(result).to match(%r{\Ahttps://raw\.githubusercontent\.com/acme/widgets/bug-report-media/})
    end
  end

  describe "#merge_upstream" do
    it "POSTs to the merge-upstream endpoint with the branch" do
      stub = stub_request(:post, "https://api.github.com/repos/acme/widgets/merge-upstream")
        .with(body: { branch: "main" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                   body: { merge_type: "fast-forward", base_branch: "main", message: "ok" }.to_json)

      result = GithubClient.for(repository: repository, user: user).merge_upstream("acme/widgets", "main")

      expect(stub).to have_been_requested
      expect(result.merge_type).to eq("fast-forward")
    end

    it "propagates a conflict (409) as Octokit::Conflict" do
      stub_request(:post, "https://api.github.com/repos/acme/widgets/merge-upstream")
        .to_return(status: 409, headers: { "Content-Type" => "application/json" },
                   body: { message: "merge conflict" }.to_json)

      expect {
        GithubClient.for(repository: repository, user: user).merge_upstream("acme/widgets", "main")
      }.to raise_error(Octokit::Conflict)
    end
  end
end
