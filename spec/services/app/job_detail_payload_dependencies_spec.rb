require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe App::JobDetailPayload, :ci_only do
  include AppRepositoryConfig

  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user) }

  def payload_for(job)
    described_class.build(job: job, user: user)
  end

  def workflows_payload_for(job)
    described_class.workflows(job: job, user: user)
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:cached] || payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  def actions_without_config_refresh(job)
    actions = nil
    expect { actions = payload_for(job).fetch(:actions) }.not_to have_enqueued_job(RefreshRepoDefaultBranchSyrusYmlJob)
    expect(FakeRepositoryContentProvider.calls).to be_empty
    actions
  end

  describe "dependencies" do
    it "serializes epic dependency targets" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      blocker = Factories.epic(user: user, repository: repo, title: "Pave the road", state: "ready")
      JobDependency.create!(job: job, depends_on_epic: blocker, source: "manual", created_by_user: user)

      dependency = payload_for(job).fetch(:dependencies).sole

      expect(dependency[:succeeded]).to be(false)
      expect(dependency[:depends_on_job]).to be_nil
      expect(dependency[:depends_on_epic]).to include(
        id: blocker.id,
        display_number: blocker.slug,
        title: "Pave the road",
        state: "ready",
        repository_slug: repo.slug,
        epic_path: "/epics/#{blocker.id}"
      )
    end

    it "does not probe runtime ownership for dependency target jobs" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      blocker = Factories.job_record(user: user, repository: repo, state: "implemented")
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_by_user: user)

      dependency = nil
      queries = capture_sql { dependency = payload_for(job).fetch(:dependencies).sole }
      3.times do
        other = Factories.job_record(user:, repository: repo, state: "implemented")
        JobDependency.create!(job:, depends_on_job: other, source: "manual", created_by_user: user)
      end
      many = capture_sql { payload_for(job.reload) }
      ownership = /FROM ["`]?work_unit_members["`]?/i
      expect(many.grep(ownership).size).to be <= queries.grep(ownership).size

      expect(dependency.fetch(:depends_on_job)).to include(
        id: blocker.id,
        summary_state: "implemented"
      )
    end

    it "serializes dependency target epic membership" do
      epic = Factories.epic(user: user, repository: repo, state: "in_progress")
      job = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")
      blocker = Factories.job_record(user: user, repository: repo, epic: epic, state: "implemented")
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_by_user: user)

      dependency = payload_for(job).fetch(:dependencies).sole

      expect(dependency.fetch(:depends_on_job)).to include(
        id: blocker.id,
        epic_id: epic.id,
        summary_state: "implemented"
      )
    end

    it "reuses the job detail active work unit lookup across runtime predicates" do
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      # Other panels independently read memberships. Measure only the runtime
      # predicates' shared lookup, which needs at most one read for an empty job.
      PerformanceLogging::Store.clear!
      allow(PerformanceLogging).to receive(:enabled?).and_return(true)
      allow(PerformanceLogging).to receive(:slow_phase_threshold_ms).and_return(0.0)
      payload = payload_for(job)
      lookups = PerformanceLogging::Store.recent.select do |event|
        event["event"] == PerformanceLogging::SLOW_PHASE_EVENT && event["phase"] == "job_detail.job.active_work_units"
      end
      reads = lookups.sole.fetch("top_sql_fingerprints").select { |row| row.fetch("sample_sql").match?(/FROM ["`]?work_unit_members["`]?/i) }
      expect(reads.sum { |row| row.fetch("count") }).to be <= 1

      expect(payload.dig(:job, :summary_state)).to eq("implemented")
      expect(payload.dig(:actions, :can_start)).to be(false)
    ensure
      PerformanceLogging::Store.clear!
    end

    it "clears unsatisfied dependencies once dependencies_overridden_at is set" do
      job = Factories.job_record(user: user, repository: repo, state: "running")
      blocker = Factories.job_record(user: user, repository: repo, state: "approved", approved_at: Time.current)
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_by_user: user)

      expect(payload_for(job).fetch(:unsatisfied_dependencies)).not_to be_empty

      job.update!(dependencies_overridden_at: Time.current)

      expect(payload_for(job).fetch(:unsatisfied_dependencies)).to be_empty
    end

    it "serializes the Epic release gate as an unsatisfied dependency" do
      epic = Factories.epic(user: user, repository: repo, title: "Launch train", state: "ready")
      job = Factories.job_record(user: user, repository: repo, epic: epic, state: "queued")

      dependency = payload_for(job).fetch(:unsatisfied_dependencies).sole

      expect(dependency).to include(
        id: "epic-release:#{epic.id}",
        source: "epic_release",
        manual: false,
        pending: false,
        succeeded: false,
        depends_on_job: nil
      )
      expect(dependency.fetch(:depends_on_epic)).to include(
        id: epic.id,
        display_number: epic.slug,
        title: "Launch train",
        state: "ready",
        repository_slug: repo.slug,
        epic_path: "/epics/#{epic.id}"
      )
    end

    it "loads dependency rows once for dependencies and unsatisfied dependencies" do
      job = Factories.job_record(user: user, repository: repo, state: "queued")
      satisfied = Factories.job_record(user: user, repository: repo, state: "closed", closure_reason: "pr_merged")
      unsatisfied = Factories.job_record(user: user, repository: repo, state: "implemented")
      JobDependency.create!(job: job, depends_on_job: satisfied, source: "manual", created_by_user: user)
      JobDependency.create!(job: job, depends_on_job: unsatisfied, source: "manual", created_by_user: user)

      queries = capture_sql { payload_for(job) }
      dependency_loads = queries.select do |sql|
        sql.match?(/FROM "?job_dependencies"? WHERE "?job_dependencies"?\."?job_id"? =/)
      end

      expect(dependency_loads.size).to be <= 1
    end
  end

  describe "#actions_json can_run_visual_review" do
    # `.syrus.yml` is read through RepositoryContent (RepoDefaultBranchSyrusYml) rather
    # than the local bare clone: job-detail payloads are built on the web
    # tier, and web pods don't mount the worker's on-disk bare clone (see
    # "Deploy target" in CLAUDE.md — "Web pods don't need this volume"). No
    # $SYRUS_DATA_ROOT clone is created anywhere in this describe block,
    # simulating that environment; `.syrus.yml` comes from the fake content
    # provider.
    let(:user) { Factories.user(github_token: "ghp_test") }

    around do |example|
      previous_cache = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      example.run
    ensure
      Rails.cache = previous_cache
    end

    def stub_syrus_yml(content)
      stub_repository_content(repo, files: content ? { SyrusYml::CONFIG_FILE => content } : {})
      RepoDefaultBranchSyrusYml.new(repository: repo, user: user).resolve
    end

    it "is true for an implemented job when .syrus.yml enables visual_review" do
      stub_syrus_yml("visual_review:\n  enabled: true\n")
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).dig(:actions, :can_run_visual_review)).to be(true)
    end

    it "is false when .syrus.yml explicitly disables visual_review" do
      stub_syrus_yml("visual_review:\n  enabled: false\n")
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).dig(:actions, :can_run_visual_review)).to be(false)
    end

    it "falls back to the always-on default when .syrus.yml has a visual_review block without an enabled key" do
      stub_syrus_yml("visual_review:\n  rounds: 2\n")
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).dig(:actions, :can_run_visual_review)).to be(true)
    end

    it "falls back to the always-on default when .syrus.yml has no visual_review block" do
      stub_syrus_yml(nil)
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).dig(:actions, :can_run_visual_review)).to be(true)
    end

    it "falls back to the always-on default when GitHub credentials are unavailable -- the web-pod scenario this bug covers" do
      # No $SYRUS_DATA_ROOT clone exists in this process at all, and this
      # job's user has no GitHub credentials either, so the only possible
      # source of an answer (GithubClient) is unreachable. The old
      # local-bare-clone read degraded the exact same way when the clone
      # was absent -- both must fall back rather than raise.
      credentialless_user = Factories.user
      credentialless_repo = Factories.repository(user: credentialless_user)
      job = Factories.job_record(user: credentialless_user, repository: credentialless_repo, state: "implemented")

      expect(described_class.build(job: job, user: credentialless_user).dig(:actions, :can_run_visual_review)).to be(true)
    end

    it "is false for a job that is not implemented or approved, even when configured" do
      stub_syrus_yml("visual_review:\n  enabled: true\n")
      job = Factories.job_record(user: user, repository: repo, state: "running")

      expect(payload_for(job).dig(:actions, :can_run_visual_review)).to be(false)
    end

    it "does not read visual review config for jobs that cannot run visual actions" do
      job = Factories.job_record(user: user, repository: repo, state: "running")

      expect(actions_without_config_refresh(job)).to include(can_run_visual_review: false, can_run_visual_diff: false)
    end

    it "is false for an implemented job with an active run" do
      stub_syrus_yml("visual_review:\n  enabled: true\n")
      job = Factories.job_record(user: user, repository: repo, state: "implemented")
      job.runs.create!(trigger_kind: "manual_visual_review", agent_provider: job.agent_provider)

      expect(payload_for(job).dig(:actions, :can_run_visual_review)).to be(false)
    end

    it "reuses one cached .syrus.yml load for deploy and visual-review action gates" do
      stub_syrus_yml(<<~YAML)
        deploy:
          run: bin/deploy
        visual_review:
          enabled: true
      YAML
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      reads = []
      capture = lambda do |*, event|
        key = event[:key].to_s
        reads << key if key.start_with?(RepoDefaultBranchSyrusYmlCache::NAMESPACE)
      end
      before = FakeRepositoryContentProvider.calls.dup
      actions = ActiveSupport::Notifications.subscribed(capture, "cache_read.active_support") do
        payload_for(job).fetch(:actions)
      end

      expect(actions).to include(can_deploy: true, can_run_visual_review: true)
      expect(reads).not_to be_empty
      expect(reads.tally.values).to all(be <= 1)
      expect(FakeRepositoryContentProvider.calls).to eq(before)
    end
  end

  describe "#actions_json can_deploy and #deploy" do
    # `.syrus.yml` is read through RepositoryContent (RepoDefaultBranchSyrusYml) rather
    # than the local bare clone: job-detail payloads are built on the web
    # tier, and web pods don't mount the worker's on-disk bare clone (see
    # "Deploy target" in CLAUDE.md — "Web pods don't need this volume"). No
    # $SYRUS_DATA_ROOT clone is created anywhere in this describe block,
    # simulating that environment; `.syrus.yml` comes from the fake content
    # provider.
    let(:user) { Factories.user(github_token: "ghp_test") }

    around do |example|
      previous_cache = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      example.run
    ensure
      Rails.cache = previous_cache
    end

    def stub_syrus_yml(content)
      stub_repository_content(repo, files: content ? { SyrusYml::CONFIG_FILE => content } : {})
      RepoDefaultBranchSyrusYml.new(repository: repo, user: user).resolve
    end

    it "is true for an implemented job when .syrus.yml configures deploy" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).dig(:actions, :can_deploy)).to be(true)
    end

    it "is false when .syrus.yml has no deploy block" do
      stub_syrus_yml(nil)
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).dig(:actions, :can_deploy)).to be(false)
    end

    it "is false for a job that has not been implemented yet, even when configured" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")
      job = Factories.job_record(user: user, repository: repo, state: "running")

      expect(payload_for(job).dig(:actions, :can_deploy)).to be(false)
    end

    it "does not read deploy config for jobs that cannot deploy" do
      job = Factories.job_record(user: user, repository: repo, state: "running")

      expect(actions_without_config_refresh(job).fetch(:can_deploy)).to be(false)
    end

    it "does not read preview config for jobs that cannot start previews" do
      job = Factories.job_record(user: user, repository: repo, state: "running")

      expect(actions_without_config_refresh(job).fetch(:can_start_preview)).to be(false)
    end

    it "is true for a closed job that landed, when configured" do
      stub_syrus_yml("deploy:\n  run: bin/deploy\n")
      job = Factories.job_record(user: user, repository: repo, state: "closed", landed_sha: "abc123")

      expect(payload_for(job).dig(:actions, :can_deploy)).to be(true)
    end

    it "includes the latest deploy workflow's status" do
      stub_syrus_yml(nil)
      job = Factories.job_record(user: user, repository: repo, state: "implemented")
      Workflow.create!(job: job, trigger_kind: "deploy", state: "succeeded", finished_at: 1.hour.ago)
      latest = Workflow.create!(job: job, trigger_kind: "deploy", state: "running", started_at: Time.current)

      deploy = payload_for(job).fetch(:deploy)

      expect(deploy).to include(id: latest.id, state: "running")
    end

    it "is nil when no deploy workflow exists" do
      stub_syrus_yml(nil)
      job = Factories.job_record(user: user, repository: repo, state: "implemented")

      expect(payload_for(job).fetch(:deploy)).to be_nil
    end
  end

  describe "#delivery_status" do
    it "exposes the job's derived apparent delivery status" do
      job = Factories.job_record(user: user, repository: repo, state: "approved")

      expect(payload_for(job).dig(:job, :delivery_status)).to eq(:approved_for_local_landing)
    end
  end

  describe "delivery track, PR links, and send_job_upstream" do
    def upstream_export_syrus_yml
      <<~YAML
        delivery:
          upstream_export:
            enabled: true
          ref_movement_actions:
            send_job_upstream:
              enabled: true
              source: { kind: job_branch }
              target: { kind: upstream_intake }
              mode: manual_pr
      YAML
    end

    it "defaults delivery_track and delivery_target_ref for a repository with no delivery config" do
      job = Factories.job_record(user: user, repository: repo, state: "approved")

      payload = payload_for(job).fetch(:job)

      expect(payload[:delivery_track]).to eq("default")
      expect(payload[:delivery_target_ref]).to eq(repo.default_branch)
    end

    it "exposes pr_links for the job, one entry per role" do
      job = Factories.job_record(user: user, repository: repo, state: "implemented")
      JobPrLink.record!(
        job: job,
        role: JobPrLink::ROLE_LOCAL,
        source_repository_id: repo.id,
        source_ref: "syrus/issue-1",
        target_repository_id: repo.id,
        target_ref: "main",
        pr_number: 42
      )

      pr_links = payload_for(job).fetch(:pr_links)

      expect(pr_links).to contain_exactly(
        include(
          role: "local",
          source_ref: "syrus/issue-1",
          target_ref: "main",
          pr_number: 42,
          pr_url: "https://github.com/#{repo.owner}/#{repo.name}/pull/42"
        )
      )
    end

    it "reports can_send_job_upstream as false with no blocked reason when the repository hasn't configured the action" do
      job = Factories.job_record(user: user, repository: repo, state: "approved")

      actions = payload_for(job).fetch(:actions)

      expect(actions[:can_send_job_upstream]).to be(false)
      expect(actions[:send_job_upstream_blocked_reason]).to be_nil
    end

    it "reports can_send_job_upstream as true once send_job_upstream is configured and the job is eligible" do
      canonical = Factories.repository(user: user, default_branch: "main")
      fork_repo = Factories.repository(user: user, default_branch: "main", upstream_repository: canonical)
      write_bare_clone(fork_repo, syrus_yml: upstream_export_syrus_yml)
      job = Factories.job_record(user: user, repository: fork_repo, state: "approved", branch_name: "syrus/issue-9")

      actions = payload_for(job).fetch(:actions)

      expect(actions[:can_send_job_upstream]).to be(true)
      expect(actions[:send_job_upstream_blocked_reason]).to be_nil
    end

    it "surfaces the blocked reason when send_job_upstream is configured but the job isn't eligible" do
      canonical = Factories.repository(user: user, default_branch: "main")
      fork_repo = Factories.repository(user: user, default_branch: "main", upstream_repository: canonical)
      write_bare_clone(fork_repo, syrus_yml: upstream_export_syrus_yml)
      job = Factories.job_record(user: user, repository: fork_repo, state: "approved", branch_name: nil)

      actions = payload_for(job).fetch(:actions)

      expect(actions[:can_send_job_upstream]).to be(false)
      expect(actions[:send_job_upstream_blocked_reason]).to include("no branch")
    end
  end
end
