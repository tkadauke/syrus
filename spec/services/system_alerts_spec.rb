require "rails_helper"

RSpec.describe SystemAlerts do
  def alert_for(user, id)
    described_class.active_for(user: user).select { |alert| alert.id == id }.sole
  end

  describe ".active_for" do
    it "returns no alerts for a healthy user" do
      user = Factories.user
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)
      expect(described_class.active_for(user: user)).to be_empty
    end

    it "returns no alerts for an anonymous request (user: nil)" do
      expect(described_class.active_for(user: nil)).to eq([])
    end

    it "shows admins a global warning while plugin safe mode or quarantine is active" do
      user = Factories.user(admin: true)
      quarantine_plugin("weather", reason: "changed")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = described_class.active_for(user: user).find { |candidate| candidate.id == "plugin_recovery_mode" }

      expect(alert).to have_attributes(severity: :warn, cta: { text: "Review plugins", path: "/admin/plugins" })
    end

    describe "open invariant violations" do
      def record_violation(key, subject_id)
        InvariantViolation.create!(invariant_key: key, fingerprint: "#{key}:Job:#{subject_id}", severity: "critical",
                                   subject_type: "Job", subject_id: subject_id, message_params: {}, details: {},
                                   first_detected_at: Time.current, last_detected_at: Time.current)
      end

      # Content of the banner the syrus_dev plugin contributes; core itself
      # never raises it (see the last example).
      def invariant_alert(_user = nil) = Syrus::Host::Invariants.open_violations_alert

      before { allow(DataRootDiskUsage).to receive(:current).and_return(nil) }

      it "warns admins, summarising open violations per invariant" do
        record_violation("retry_storms", 1)
        record_violation("retry_storms", 2)
        record_violation("failed_blockers", 3)

        alert = invariant_alert(Factories.user(admin: true))

        expect(alert).to have_attributes(severity: :warn, title: I18n.t("services.invariants.alert.title"))
        expect(alert.message).to include("3", "Deterministic failures are not retried as transient (2)", "Failed Jobs do not silently block other work (1)")
      end

      it "changes its dismissal key when the set of open violations changes" do
        admin = Factories.user(admin: true)
        record_violation("retry_storms", 1)
        first_key = invariant_alert(admin).dismissal_key

        record_violation("retry_storms", 2)

        expect(invariant_alert(admin).dismissal_key).not_to eq(first_key)
      end

      it "goes quiet once every violation resolves" do
        record = record_violation("retry_storms", 1)
        expect(invariant_alert).to be_present

        record.update!(resolved_at: Time.current)
        expect(invariant_alert).to be_nil
      end

      # Regression: the banner showed to every admin. It is Syrus-developer
      # diagnostics and appears only where the syrus_dev plugin is enabled.
      it "is not raised by core without the syrus_dev plugin" do
        record_violation("retry_storms", 1)
        allow(Syrus::Plugin::Dispatch).to receive(:call).and_call_original
        allow(Syrus::Plugin::Dispatch).to receive(:call).with(:work_policy, :system_alerts, anything).and_return([])

        ids = described_class.active_for(user: Factories.user(admin: true)).map(&:id)
        expect(ids).not_to include("invariant_violations")
      end
    end

    it "keeps the recovery alert for a built-in-only install without a fleet divergence alert" do
      user = Factories.user(admin: true)
      allow(PluginDesiredState::Publisher).to receive(:publish!)
      release = PluginRelease.create!(name: "core_thing", version: "1.0.0", content_digest: "b" * 64,
        source: "bundled", trust_label: "official", size_bytes: 0)
      PluginInstallation.create!(plugin_name: "core_thing", plugin_release: release)
      PluginDesiredState.current.update!(revision: 5)
      InstanceVersion.create!(hostname: "stale", role: "web", version: "sha", started_at: 2.hours.ago,
        last_heartbeat_at: 1.hour.ago, plugin_set_revision: 1, plugin_set_details: { "plugins" => [] })
      quarantine_plugin("core_thing", reason: "failed to load")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      ids = described_class.active_for(user: user).map(&:id)

      expect(ids).to include("plugin_recovery_mode")
      expect(ids).not_to include("plugin_fleet_divergence")
    end

    describe "plugin fleet divergence lifecycle" do
      let(:admin) { Factories.user(admin: true) }

      before do
        allow(PluginDesiredState::Publisher).to receive(:publish!)
        allow(DataRootDiskUsage).to receive(:current).and_return(nil)
        release = PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: Digest::SHA256.hexdigest("archive"),
          source: "upload", trust_label: "unsigned_local", size_bytes: 7)
        PluginArtifacts.store!(release, StringIO.new("archive"))
        PluginInstallation.create!(plugin_name: "weather", plugin_release: release, roles: [ "web" ])
        PluginDesiredState.current.update!(revision: 2)
        PluginDesiredState.current.update_column(:updated_at, 3.hours.ago)
        @process = InstanceVersion.create!(hostname: "lagging", role: "web", version: "sha", started_at: 4.hours.ago,
          last_heartbeat_at: Time.current, plugin_set_revision: 1, plugin_set_details: { "plugins" => [] })
      end

      def divergence_ids = described_class.active_for(user: admin).map(&:id).grep("plugin_fleet_divergence")
      def outbound_ids = described_class.outbound_alerts.map(&:id).grep("plugin_fleet_divergence")
      def beat! = @process.update!(last_heartbeat_at: Time.current)

      it "stays silent during the grace period, alerts after it, and clears on recovery" do
        travel_to(Time.zone.parse("2026-11-20 12:00:00")) do
          beat!
          expect(divergence_ids).to be_empty
          expect(outbound_ids).to be_empty
        end
        travel_to(Time.zone.parse("2026-11-20 12:04:00")) do
          beat!
          expect(divergence_ids).to be_empty
        end
        travel_to(Time.zone.parse("2026-11-20 12:05:30")) do
          beat!
          expect(divergence_ids).to eq([ "plugin_fleet_divergence" ])
          expect(outbound_ids).to eq([ "plugin_fleet_divergence" ])
          @process.update!(plugin_set_revision: 2, plugin_set_digest: Digest::SHA256.hexdigest(JSON.generate([
            { "name" => "weather", "version" => "1.0.0", "digest" => Digest::SHA256.hexdigest("archive"), "size" => 7 }
          ])))
          expect(divergence_ids).to be_empty
          expect(outbound_ids).to be_empty
        end
      end

      it "never warns when convergence happens before the threshold and gives a later mismatch a fresh grace period" do
        digest = Digest::SHA256.hexdigest(JSON.generate([
          { "name" => "weather", "version" => "1.0.0", "digest" => Digest::SHA256.hexdigest("archive"), "size" => 7 }
        ]))
        travel_to(Time.zone.parse("2026-11-20 12:00:00")) { beat!; expect(divergence_ids).to be_empty }
        travel_to(Time.zone.parse("2026-11-20 12:03:00")) do
          @process.update!(plugin_set_revision: 2, plugin_set_digest: digest, last_heartbeat_at: Time.current)
          expect(divergence_ids).to be_empty
        end
        travel_to(Time.zone.parse("2026-11-20 12:20:00")) do
          @process.update!(plugin_set_revision: 1, plugin_set_digest: nil, last_heartbeat_at: Time.current)
          expect(divergence_ids).to be_empty
        end
        travel_to(Time.zone.parse("2026-11-20 12:25:30")) do
          beat!
          expect(divergence_ids).to eq([ "plugin_fleet_divergence" ])
        end
      end

      it "gives a later episode at the same revision a new fingerprint and lets it notify and render after the first was delivered and dismissed" do
        digest = Digest::SHA256.hexdigest(JSON.generate([
          { "name" => "weather", "version" => "1.0.0", "digest" => Digest::SHA256.hexdigest("archive"), "size" => 7 }
        ]))
        allow(SystemAlertDelivery).to receive(:configured?).and_return(true)
        allow_any_instance_of(SystemAlertDelivery).to receive(:deliver_to_sinks)
        def divergence_alert = described_class.active_for(user: admin).find { |a| a.id == "plugin_fleet_divergence" }

        travel_to(Time.zone.parse("2026-11-20 12:00:00")) { beat!; divergence_alert }
        first = travel_to(Time.zone.parse("2026-11-20 12:06:00")) do
          beat!
          alert = divergence_alert
          SystemAlertDelivery.deliver(described_class.outbound_alerts)
          alert
        end
        # Uninterrupted episode keeps a stable fingerprint across refreshes.
        travel_to(Time.zone.parse("2026-11-20 12:08:00")) do
          beat!
          expect(divergence_alert.dismissal_key).to eq(first.dismissal_key)
        end
        travel_to(Time.zone.parse("2026-11-20 12:09:00")) do
          @process.update!(plugin_set_revision: 2, plugin_set_digest: digest, last_heartbeat_at: Time.current)
          expect(divergence_alert).to be_nil
        end
        travel_to(Time.zone.parse("2026-11-20 12:20:00")) do
          @process.update!(plugin_set_revision: 1, plugin_set_digest: nil, last_heartbeat_at: Time.current)
          expect(divergence_alert).to be_nil
        end
        travel_to(Time.zone.parse("2026-11-20 12:26:00")) do
          beat!
          second = divergence_alert
          expect(second.dismissal_key).not_to eq(first.dismissal_key)
          expect { SystemAlertDelivery.deliver(described_class.outbound_alerts) }
            .to change { SystemAlertNotification.where(dismissal_key: second.dismissal_key).count }.from(0).to(1)
        end
      end
    end

    it "surfaces a github-token-blocked alert when the user is flagged" do
      user = Factories.user
      user.mark_gh_api_blocked!("Resource not accessible by personal access token")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = alert_for(user, "github_token_scope:#{user.id}")

      expect(alert.severity).to eq(:alarm)
      expect(alert.title).to match(/GitHub API access/i)
      # Verbatim API response is wrapped in <code> for visual contrast
      # with the surrounding prose.
      expect(alert.message).to include("<code>Resource not accessible by personal access token</code>")
      expect(alert.action_steps.size).to be >= 2
      guidance = alert.action_steps.join(" ")
      expect(guidance).to include("https://github.com/settings/tokens/new")
      expect(guidance).to include("<code>repo</code>", "<code>public_repo</code>")
      expect(guidance).to include("<code>workflow</code> scope is optional")
      expect(guidance).to include("Fine-grained PATs remain supported")
      expect(guidance).not_to include("personal-access-tokens/new")
      expect(alert.cta).to eq(text: "Update token", path: "/credentials")
    end

    it "does not deliver outbound notifications while rendering UI alerts" do
      user = Factories.user
      user.mark_gh_api_blocked!("Resource not accessible by personal access token")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)
      url = "https://alerts.example.test/syrus"
      stub_const("ENV", ENV.to_h.merge("SYRUS_ALERT_WEBHOOK_URL" => url, "SYRUS_ALERT_EMAIL_TO" => nil))
      webhook = stub_request(:post, url).to_return(status: 204)

      expect {
        expect(alert_for(user, "github_token_scope:#{user.id}").severity).to eq(:alarm)
      }.not_to change(SystemAlertNotification, :count)

      expect(webhook).not_to have_been_requested
    end

    it "computes outbound candidates without requiring a browser request" do
      user = Factories.user
      user.mark_gh_api_blocked!("Resource not accessible by personal access token")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alerts = described_class.outbound_alerts

      expect(alerts.map(&:id)).to include("github_token_scope:#{user.id}")
    end

    it "surfaces GitHub App installation rate limits separately from PAT credential guidance" do
      user = Factories.user
      installation = Factories.installation(
        user: user,
        account_login: "acme",
        gh_api_blocked_at: Time.current,
        gh_api_blocked_reason: "API rate limit exceeded for installation ID 123",
        gh_rate_limit_remaining: 0,
        gh_rate_limit_reset_at: Time.zone.parse("2026-09-11T23:00:00Z"),
        gh_rate_limit_resource: "core"
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      travel_to(Time.zone.parse("2026-09-11T21:00:00Z")) do
        alert = described_class.active_for(user: user).detect { |candidate| candidate.id == "github_installation_api:#{installation.id}" }

      expect(alert.title).to eq("GitHub App API access is rate-limited.")
      expect(alert.message).to include("acme")
      expect(alert.message).to include("resets <time")
      expect(alert.message).to include(">in 2h<")
      expect(alert.message).not_to match(/>\s*20\d\d-\d\d-\d\dT/)
      expect(alert.action_steps.join).to include("PAT rotation will not fix")
      expect(alert.cta).to eq(text: "GitHub App settings", path: "/admin/github_app/confirm")
      expect(alert.message).not_to include("2026-09-11T23:00:00Z</code>")
      end
    end

    it "html-escapes the verbatim API reason before wrapping in <code> (untrusted content)" do
      user = Factories.user
      user.mark_gh_api_blocked!("oops <script>alert(1)</script>")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)
      alert = alert_for(user, "github_token_scope:#{user.id}")
      expect(alert.message).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
      expect(alert.message).not_to include("<script>")
    end

    it "alert id is stable per user — same user, same id, so banners can be deduplicated" do
      user = Factories.user
      user.mark_gh_api_blocked!("anything")
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)
      first  = alert_for(user, "github_token_scope:#{user.id}")
      second = alert_for(user, "github_token_scope:#{user.id}")
      expect(first.id).to eq(second.id)
    end

    it "surfaces low Codex usage warnings" do
      user = Factories.user(
        codex_usage_status: "warning",
        codex_usage_snapshot: {
          "remaining_percent" => 12.4,
          "primary" => { "label" => "5h", "remaining_percent" => 12.4, "reset_at" => "2026-07-30T18:00:00Z" },
          "secondary" => { "label" => "weekly", "remaining_percent" => 88.2, "reset_at" => "2026-08-05T18:00:00Z" }
        }
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      travel_to Time.zone.parse("2026-08-03T13:00:00Z") do
        alert = alert_for(user, "codex_usage:#{user.id}")

        expect(alert.id).to eq("codex_usage:#{user.id}")
        expect(alert.dismissal_key).to include("2026-07-30T18:00:00Z")
        expect(alert.severity).to eq(:warn)
        expect(alert.title).to include("low")
        expect(alert.message).to include("5h 12% remaining")
        expect(alert.message).to include("weekly 88% remaining")
        expect(alert.message).to include("Usage resets in less than a minute.")
        expect(alert.message).not_to include("The next reset is around")
        expect(alert.cta).to eq(text: "Open agent settings", path: "/settings/agent")
        expect(alert.actions).to contain_exactly(
          include(text: "Recheck Codex", path: "/api/v1/app/credentials/recheck_provider_availability")
        )
        expect(alert.action_steps.join(" ")).not_to include("Override only")
      end
    end

    it "surfaces resume override on low Codex usage only when the pause threshold is crossed" do
      user = Factories.user(
        provider_availability_pause_thresholds: { "codex" => 20 },
        codex_usage_status: "warning",
        codex_usage_snapshot: {
          "remaining_percent" => 12.4,
          "primary" => { "label" => "5h", "remaining_percent" => 12.4, "reset_at" => "2026-07-30T18:00:00Z" }
        }
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = alert_for(user, "codex_usage:#{user.id}")

      expect(alert.actions).to include(
        include(text: "Recheck Codex", path: "/api/v1/app/credentials/recheck_provider_availability"),
        include(text: "Resume Codex anyway", path: "/api/v1/app/credentials/override_provider_availability", destructive: false)
      )
      expect(alert.action_steps.join(" ")).to include("Override only")
    end

    it "renders the Codex reset timestamp as a relative duration" do
      user = Factories.user(
        codex_usage_status: "warning",
        codex_usage_snapshot: {
          "secondary" => { "label" => "weekly", "remaining_percent" => 19.0, "reset_at" => "2026-08-08T18:00:00Z" }
        }
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      travel_to Time.zone.parse("2026-08-06T13:00:00Z") do
        alert = alert_for(user, "codex_usage:#{user.id}")

        expect(alert.message).to include("Usage resets in 2 days, 5 hours.")
        expect(alert.message).not_to include("2026-08-08T18:00:00Z")
      end
    end

    it "keeps low Codex usage banner after later successful Codex evidence" do
      user = Factories.user
      ProviderAvailabilityEvidence.record_codex_probe!(
        user: user,
        status: "warning",
        snapshot: {
          "remaining_percent" => 18.0,
          "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
        },
        message: "Codex usage has 18% remaining.",
        observed_at: 2.minutes.ago
      )
      user.update!(
        codex_usage_status: "warning",
        codex_usage_observed_at: 2.minutes.ago,
        codex_usage_snapshot: {
          "remaining_percent" => 18.0,
          "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
        }
      )
      ProviderAvailabilityEvidence.record_codex_success!(
        user: user,
        source: "chat_turn_success",
        model: "gpt-5.5",
        observed_at: 1.minute.ago
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = alert_for(user, "codex_usage:#{user.id}")

      expect(alert.id).to eq("codex_usage:#{user.id}")
      expect(alert.severity).to eq(:warn)
      expect(alert.message).to include("weekly 18% remaining")
    end

    it "surfaces expired provider auth with a direct credentials action" do
      user = Factories.user
      repository = Factories.repository(user: user)
      job = Factories.job(repository: repository, user: user, agent_provider: "codex")
      run = Run.create!(
        job: job,
        user: user,
        step: job.latest_workflow.first_step,
        trigger_kind: "initial",
        state: "failed",
        agent_provider: "codex",
        agent_outcome: "turn_failed",
        finished_at: 2.minutes.ago
      )
      run.create_run_failure_classification!(
        classification: "provider_auth_expired",
        confidence: 0.95,
        retryable: false,
        reason: "expired auth",
        classified_at: Time.current
      )
      ProviderAvailabilityEvidence.record_invocation_auth_error!(
        run: run,
        message: "HTTP 401 token_expired: Your access token could not be refreshed. Please sign in again.",
        http_status: 401,
        observed_at: 2.minutes.ago
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = described_class.active_for(user: user).find { |candidate| candidate.id == "provider_auth:codex:#{user.id}" }

      expect(alert).to have_attributes(
        severity: :alarm,
        title: "Codex sign-in expired.",
        cta: { text: "Open credentials", path: "/credentials" }
      )
      expect(alert.message).to include("Syrus cannot start Codex-backed work")
      expect(alert.actions).to contain_exactly(
        include(text: "Recheck Codex", path: "/api/v1/app/credentials/recheck_provider_availability")
      )
      expect(described_class.active_for(user: user).map(&:id)).not_to include("codex_usage:#{user.id}")

      user.update!(codex_auth_mode: "api_key", codex_api_key: "old-key")
      account = user.default_provider_account("codex")
      account.update!(credential_payload: account.credential_payload.merge("codex_api_key" => "replacement"))
      ProviderCredentialRecovery.commit!(user: user, provider: "codex", provider_account: account.reload)

      expect(described_class.active_for(user: user).map(&:id)).not_to include("provider_auth:codex:#{user.id}")
    end

    it "adds a scoped reauthorization modal action for connectable providers" do
      user = Factories.user
      repository = Factories.repository(user: user)
      job = Factories.job(repository: repository, user: user, agent_provider: "claude")
      run = Run.create!(
        job: job,
        user: user,
        step: job.latest_workflow.first_step,
        trigger_kind: "initial",
        state: "failed",
        agent_provider: "claude",
        agent_outcome: "turn_failed",
        finished_at: 2.minutes.ago
      )
      run.create_run_failure_classification!(
        classification: "provider_auth_expired",
        confidence: 0.95,
        retryable: false,
        reason: "expired auth",
        classified_at: Time.current
      )
      ProviderAvailabilityEvidence.record_invocation_auth_error!(
        run: run,
        message: "HTTP 401 token_expired: Please sign in again.",
        http_status: 401,
        observed_at: 2.minutes.ago
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = described_class.active_for(user: user).find { |candidate| candidate.id == "provider_auth:claude:#{user.id}" }

      expect(alert.actions).to include(
        include(text: "Reauthorize Claude Code", kind: "reauthorize_provider", provider: "claude"),
        include(text: "Recheck Claude Code", method: "post", path: "/api/v1/app/credentials/recheck_provider_availability")
      )
    end

    it "uses cached provider availability for Codex usage alerts" do
      user = Factories.user
      user.update!(codex_usage_status: "exhausted", codex_usage_snapshot: {})
      App::ProviderAvailability.clear_cache!(user: user, provider: "codex")
      cached = App::ProviderAvailability.for_user(user, "codex")
      expect(cached.dig(:usage, :status)).to eq("exhausted")
      user.codex_usage_status = nil
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alerts = described_class.active_for(user: user)

      expect(alerts).to include(have_attributes(id: "codex_usage:#{user.id}", severity: :alarm))
    end

    it "surfaces exhausted Codex usage as an alarm" do
      user = Factories.user(codex_usage_status: "exhausted", codex_usage_snapshot: {})
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = alert_for(user, "codex_usage:#{user.id}")

      expect(alert.severity).to eq(:alarm)
      expect(alert.title).to include("reached")
      expect(alert.actions).to include(
        include(text: "Resume Codex anyway", path: "/api/v1/app/credentials/override_provider_availability", destructive: true)
      )
    end

    it "hides resume override for exhausted Codex usage when provider pauses are disabled" do
      user = Factories.user(
        provider_availability_pause_thresholds: { "codex" => 0 },
        codex_usage_status: "exhausted",
        codex_usage_snapshot: {}
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = alert_for(user, "codex_usage:#{user.id}")

      expect(alert.severity).to eq(:alarm)
      expect(alert.actions.map { |action| action[:text] }).not_to include("Resume Codex anyway")
    end

    it "does not surface a Codex alarm after later success suppresses bogus model-scoped evidence" do
      user = Factories.user
      repository = Factories.repository(user: user)
      job = Factories.job(repository: repository, user: user, agent_provider: "codex")
      run = Run.create!(
        job: job,
        user: user,
        step: job.latest_workflow.first_step,
        trigger_kind: "initial",
        state: "failed",
        agent_provider: "codex",
        agent_outcome: "provider_usage_limit",
        finished_at: 2.minutes.ago
      )
      ProviderAvailabilityEvidence.record_codex_invocation_failure!(
        run: run,
        model: "for",
        message: "provider usage limit exhausted for model for",
        observed_at: 2.minutes.ago
      )
      ProviderAvailabilityEvidence.record_codex_success!(
        user: user,
        source: "chat_turn_success",
        model: "gpt-5.5",
        observed_at: Time.current
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alerts = described_class.active_for(user: user)

      expect(alerts.map(&:id)).not_to include("codex_usage:#{user.id}")
      expect(alerts.map(&:message).join).not_to include("model for")
    end

    it "surfaces warning disk usage to admins with actionable details" do
      user = Factories.user(admin: true)
      allow(DataRootDiskUsage).to receive(:current).and_return(disk_snapshot(used_percent: 86, available_bytes: 9.gigabytes))

      alert = alert_for(user, "data_root_disk_usage")

      expect(alert.id).to eq("data_root_disk_usage")
      expect(alert.severity).to eq(:warn)
      expect(alert.title).to include("high")
      expect(alert.message).to include("86% full")
      expect(alert.message).to include("9.0GB available")
      expect(alert.message).to include("<code>/syrus-home/.syrus</code>")
      expect(alert.action_steps.join).to include("/syrus-home/.syrus/workflows")
      expect(alert.cta).to eq(text: "Open admin overview", path: "/admin")
    end

    it "surfaces a critical disk alert with workspace + resize guidance, without the misleading Docker copy" do
      user = Factories.user(admin: true)
      allow(DataRootDiskUsage).to receive(:current).and_return(disk_snapshot(used_percent: 99, available_bytes: 576.megabytes))

      alert = alert_for(user, "data_root_disk_usage")

      expect(alert.severity).to eq(:alarm)
      expect(alert.title).to include("critical")
      expect(alert.message).to include("99% full")
      steps = alert.action_steps.join
      expect(steps).to include("/syrus-home/.syrus/workflows")
      expect(steps).to include("resize that worker's data volume")
      # On K8s (SYRUS_SQLITE unset) the per-pod story stands; the single-host
      # Docker image-prune advice is a red herring here and stays out.
      expect(alert.message).not_to match(/Docker/i)
      expect(steps).not_to match(/docker image prune/i)
    end

    it "gives single-host Docker (SYRUS_SQLITE) the image-prune guidance instead" do
      user = Factories.user(admin: true)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_SQLITE").and_return("1")
      allow(DataRootDiskUsage).to receive(:current).and_return(disk_snapshot(used_percent: 92, available_bytes: 4.gigabytes))

      alert = alert_for(user, "data_root_disk_usage")

      steps = alert.action_steps.join
      expect(alert.message).to include("single-host Docker")
      expect(steps).to include("docker image prune")
      expect(steps).to include("/syrus-home/.syrus/workflows")
    end

    it "prefers the most-full worker's own reported usage (multi-worker) and names the pod" do
      user = Factories.user(admin: true)
      InstanceVersion.create!(hostname: "worker-a", role: "worker", version: "x", started_at: Time.current,
                              last_heartbeat_at: Time.current, data_root_used_percent: 70,
                              data_root_available_bytes: 40.gigabytes, data_root_total_bytes: 100.gigabytes,
                              data_root_path: "/syrus-home/.syrus")
      InstanceVersion.create!(hostname: "worker-b", role: "worker", version: "x", started_at: Time.current,
                              last_heartbeat_at: Time.current, data_root_used_percent: 96,
                              data_root_available_bytes: 3.gigabytes, data_root_total_bytes: 100.gigabytes,
                              data_root_path: "/syrus-home/.syrus")
      # Cached single-snapshot must NOT be used when per-pod data exists.
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = alert_for(user, "data_root_disk_usage")

      expect(alert.severity).to eq(:alarm)
      expect(alert.title).to include("worker-b")
      expect(alert.message).to include("96% full")
      expect(alert.message).to include("<code>worker-b</code>")
    end

    it "surfaces critical disk usage when free space is below 5GB" do
      user = Factories.user(admin: true)
      allow(DataRootDiskUsage).to receive(:current).and_return(disk_snapshot(used_percent: 80, available_bytes: 4.gigabytes))

      alert = alert_for(user, "data_root_disk_usage")

      expect(alert.severity).to eq(:alarm)
      expect(alert.title).to include("critical")
    end

    it "surfaces stuck main-branch repair jobs to admins" do
      freeze_time
      admin = Factories.user(admin: true)
      owner = Factories.user
      repository = Factories.repository(
        user: owner,
        main_branch_health_enabled: true,
        main_branch_repair_enabled: true,
        last_health_checked_sha: "427145bed",
        ci_health: "healthy",
        grader_health: "broken"
      )
      repair_job = repository.jobs.create!(
        user: owner,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "Fix broken main branch",
        issue_body: "fixing main",
        agent_provider: "claude",
        priority: "urgent",
        state: "triaging"
      )
      repair_job.update_columns(updated_at: 45.minutes.ago)
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = described_class.active_for(user: admin).find { |candidate| candidate.id == "stuck_main_branch_repair:#{repository.id}:#{repair_job.id}" }

      expect(alert).to have_attributes(
        severity: :alarm,
        title: "Main branch repair is stuck.",
        cta: { text: "Open stuck items", path: "/admin/stuck?refresh=1" }
      )
      expect(alert.message).to include(repository.slug, repair_job.slug, "triaging")
      expect(alert.message).to include("for 45 minutes")
      expect(alert.message).not_to match(/<code>\d{4}-\d\d-\d\dT/)
    end

    describe "stuck main-branch repair with a repair workflow" do
      let(:admin) { Factories.user(admin: true) }
      let_it_be(:owner) { Factories.user }
      let_it_be(:repository) do
        Factories.repository(
          user: owner,
          main_branch_health_enabled: true,
          main_branch_repair_enabled: true,
          last_health_checked_sha: "427145bed",
          ci_health: "healthy",
          grader_health: "broken"
        )
      end
      let!(:repair_job) do
        job = repository.jobs.create!(
          user: owner, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "Fix broken main branch", issue_body: "fixing main",
          agent_provider: "claude", priority: "urgent", state: "queued"
        )
        job.update_columns(updated_at: 45.minutes.ago)
        job
      end

      before { allow(DataRootDiskUsage).to receive(:current).and_return(nil) }

      def stuck_alert
        described_class.active_for(user: admin).find { |c| c.id == "stuck_main_branch_repair:#{repository.id}:#{repair_job.id}" }
      end


      def repair_workflow!(state:, run_state:, activity_at:)
        workflow = Workflow.create!(job: repair_job, user: owner, trigger_kind: "main_branch_repair")
        step = Step.create!(workflow: workflow, kind: "prepare", position: 0)
        run = Run.create!(job: repair_job, step: step, trigger_kind: "main_branch_repair", agent_provider: "claude")
        run.update_columns(state: run_state, started_at: activity_at, last_heartbeat_at: activity_at, updated_at: activity_at)
        step.update_columns(updated_at: activity_at)
        workflow.update_columns(state: state, updated_at: activity_at)
      end

      it "does not alert while the running workflow has a fresh Run heartbeat" do
        repair_workflow!(state: "running", run_state: "running", activity_at: 1.minute.ago)

        expect(stuck_alert).to be_nil
        expect(BaseBranchHealth.stuck_repair_job(repository)).to be_nil
      end

      it "still alerts when the running workflow's Runs and Steps are all stale" do
        repair_workflow!(state: "running", run_state: "running", activity_at: 2.hours.ago)

        expect(stuck_alert).to be_present
        expect(BaseBranchHealth.stuck_repair_job(repository)).to eq(repair_job)
      end

      it "still alerts when the only workflow is terminal" do
        repair_workflow!(state: "failed", run_state: "failed", activity_at: 1.minute.ago)

        expect(stuck_alert).to be_present
        expect(BaseBranchHealth.stuck_repair_job(repository)).to eq(repair_job)
      end

      it "still alerts when the repair Job has no workflow" do
        expect(stuck_alert).to be_present
        expect(BaseBranchHealth.stuck_repair_job(repository)).to eq(repair_job)
      end
    end

    it "surfaces no-progress main-branch repairs with a repair Job CTA" do
      admin = Factories.user(admin: true)
      owner = Factories.user
      repository = Factories.repository(
        user: owner,
        main_branch_health_enabled: true,
        main_branch_repair_enabled: true,
        ci_health: "healthy",
        grader_health: "broken"
      )
      repair_job = repository.jobs.create!(
        user: owner,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "Fix broken main branch",
        issue_body: "Commit: abc123",
        agent_provider: "claude",
        priority: "urgent",
        state: "failed",
        needs_attention: true,
        needs_attention_reason: GraderLoopProgress::NO_PROGRESS_REASON,
        needs_attention_since: Time.current
      )
      workflow = Workflow.create!(
        job: repair_job,
        trigger_kind: "main_branch_repair",
        state: "failed",
        artifacts: {
          GraderLoopProgress::STOP_ARTIFACT_KEY => {
            "failing_set" => %w[spec/a_spec.rb spec/b_spec.rb]
          }
        }
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alert = described_class.active_for(user: admin).find { |candidate| candidate.id == "no_progress_main_branch_repair:#{repair_job.id}" }

      expect(alert).to have_attributes(
        severity: :alarm,
        title: "Main branch repair stopped without progress.",
        cta: { text: "Open repair Job", path: "/jobs/#{repair_job.id}" }
      )
      expect(alert.actions).to contain_exactly(
        include(
          text: "Start planning chat",
          method: "post",
          path: "/api/v1/app/jobs/#{repair_job.id}/start_chat",
          params: include(message: include("spec/a_spec.rb", "Plan targeted follow-up work"))
        )
      )
      expect(alert.dismissal_key).to include(workflow.id.to_s)
      expect(alert.message).to include(repository.slug, repair_job.slug, "2")
    end

    it "batch-loads stuck main-branch repair blockers instead of querying per broken repository" do
      admin = Factories.user(admin: true)
      owner = Factories.user
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)
      create_repair = lambda do |index|
        repository = Factories.repository(
          user: owner,
          owner: "acme#{index}",
          name: "widgets#{index}",
          main_branch_health_enabled: true,
          main_branch_repair_enabled: true,
          last_health_checked_sha: "427145bed#{index}",
          ci_health: "healthy",
          grader_health: "broken"
        )
        repair_job = Factories.job_record(repository: repository,
          user: owner,
          kind: "direct",
          issue_number: nil,
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "Fix broken main branch",
          issue_body: "fixing main",
          agent_provider: "claude",
          priority: "urgent",
          state: "queued"
        )
        repair_job.update_columns(updated_at: 45.minutes.ago)
        "stuck_main_branch_repair:#{repository.id}:#{repair_job.id}"
      end

      expected_ids = []
      blocker_reads = lambda do
        queries = []
        callback = lambda do |*, payload|
          sql = payload[:sql]
          queries << sql if sql.match?(/FROM ["`]?jobs\b/i)
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
          alerts = described_class.active_for(user: admin)
          expect(alerts.map(&:id).grep(/\Astuck_main_branch_repair:/)).to match_array(expected_ids)
        end
        queries.size
      end

      expected_ids << create_repair.call(0)
      one = blocker_reads.call
      1.upto(4) { |index| expected_ids << create_repair.call(index) }
      expect(blocker_reads.call).to be <= one
    end

    it "does not notify about repair automation after the repository opts out" do
      admin = Factories.user(admin: true)
      owner = Factories.user
      repository = Factories.repository(user: owner)
      repair_job = repository.jobs.create!(
        user: owner,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "Fix broken main branch",
        issue_body: "Commit: abc123",
        agent_provider: "claude",
        priority: "urgent",
        state: "failed",
        needs_attention: true,
        needs_attention_reason: GraderLoopProgress::NO_PROGRESS_REASON,
        needs_attention_since: Time.current
      )
      Workflow.create!(
        job: repair_job,
        trigger_kind: "main_branch_repair",
        state: "failed",
        artifacts: { GraderLoopProgress::STOP_ARTIFACT_KEY => { "failing_set" => [ "spec/a_spec.rb" ] } }
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(nil)

      alerts = described_class.active_for(user: admin)

      expect(alerts.none? { |candidate| candidate.id == "no_progress_main_branch_repair:#{repair_job.id}" }).to be(true)
    end

    it "does not show disk usage alerts to non-admin users" do
      Factories.user(admin: true)
      user = Factories.user(admin: false)
      allow(DataRootDiskUsage).to receive(:current).and_return(disk_snapshot(used_percent: 99, available_bytes: 1.gigabyte))

      expect(described_class.active_for(user: user)).to be_empty
    end
  end

  def quarantine_plugin(name, reason:)
    safety = Syrus::PluginBootSafety.new(path: Rails.root.join("tmp", SecureRandom.uuid, "boot.json"),
      env: { "SYRUS_SAFE_MODE" => "recent" })
    safety.quarantine!(name, reason:)
    allow(Syrus::PluginBootSafety).to receive(:default).and_return(safety)
    @safety_dir = safety.path.dirname
  end

  after { FileUtils.rm_rf(@safety_dir) if @safety_dir }

  def disk_snapshot(used_percent:, available_bytes:)
    total = (available_bytes * 100).div(100 - used_percent)
    DataRootDiskUsage::Snapshot.new(
      path: "/syrus-home/.syrus", filesystem: "/dev/data", mounted_on: "/syrus-home",
      total_bytes: total, used_bytes: total - available_bytes, available_bytes:, used_percent:, observed_at: Time.current
    )
  end
end
