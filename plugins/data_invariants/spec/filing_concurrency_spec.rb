require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe DataInvariants::JobFiling, :ci_only do
  self.use_transactional_tests = false

  it "serializes filing passes from two completed checks on distinct connections" do
    plugin = PluginRecord.find_by!(name: "data_invariants")
    original = plugin.enabled?
    plugin.update!(enabled: true)
    user = Factories.user(admin: true)
    repo = Factories.repository(user: user)
    target = DataInvariants::Target.create!(name: "Concurrent checks", adapter: "syrus")
    rule = target.rules.create!(name: "Owners", job_mode: "automatic", job_policy_user_id: user.id,
      job_settings: { "repository_id" => repo.id, "requested_outcome" => "prevent_future_instances",
        "prompt_template" => "Prevent new violations", "confirmations" => 1, "minimum_age_seconds" => 0,
        "grouping_key" => "rule", "max_violations" => 2, "max_evidence_bytes" => 512,
        "cooldown_seconds" => 60, "max_active_jobs" => 2 })
    version = rule.versions.build(number: 1, sql: "SELECT id FROM owners", evaluation: { identity_generation: 1 })
    version.save!(validate: false) # Historical publication without an external connection.
    rule.update_columns(enabled: true, active_version_id: version.id)

    writers = 2.times.map do |i|
      check = rule.checks.create!(target: target, rule_version: version, trigger_kind: "manual", scheduled_at: Time.current,
        state: "completed", started_at: Time.current, finished_at: Time.current, server_time: Time.current,
        observations: { available: true }, pages_completed: 1, violation_count: 1)
      episode = rule.violations.create!(target: target, fingerprint: i.to_s, identity_values: "private",
        identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current,
        detection_count: 1, current_evidence: {})
      episode.occurrences.create!(check: check, detected_at: Time.current, fingerprint: episode.fingerprint, evidence: {})
      lambda do |barrier|
        copy = DataInvariants::Rule.find(rule.id)
        barrier.wait(:check_completed)
        copy.with_lock { copy.update_column(:pending_filing_check_id, check.id) }
        described_class.process(copy)
      end
    end
    cleanup = lambda do
      DataInvariants::JobLink.where(violation_id: rule.violations).delete_all
      DataInvariants::Filing.where(rule_id: rule.id).delete_all
      DataInvariants::Occurrence.where(check_id: rule.checks).delete_all
      [ DataInvariants::Check, DataInvariants::Violation, DataInvariants::RuleVersion ].each { |model| model.where(rule_id: rule.id).delete_all }
      rule.destroy!
      target.reload.destroy!
      repo.destroy!
      complete_memory_offboarding!(user)
      plugin.update!(enabled: original)
    end
    run_concurrent_writers(writers, cleanup: cleanup, timeout: 60, barrier_timeout: 60) do
      job = repo.jobs.sole
      expect(rule.reload.pending_filing_check_id).to be_nil
      expect(DataInvariants::JobLink.where(job_id: job.id).pluck(:violation_id)).to match_array(rule.violations.ids)
      expect(DataInvariants::Filing.find_by!(job_id: job.id).active_slot).to eq(1)
    end
  end
end
