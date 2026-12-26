require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Packs::SyrusStaging, :monitors do
  let(:repository) { Factories.repository }
  let(:pack) { described_class.new(provider_matrix: { "codex" => %w[linux macos] }) }
  let(:target_input) do
    { name: "staging-pack", base_url: "https://staging.example.com", allowed_hosts: [], repository_id: repository.id }
  end
  let(:credentials) { { staging_api: "staging-monitor-token", github_api: "staging-github-token" } }
  let(:proofs) { [] }
  let(:rules) do
    Monitors::RuleService.new(
      credential_lookup: found_credentials,
      dry_run_proof: ->(target:, definition:) { proofs << [ target, definition ]; nil }
    )
  end

  it "declares the answers an importer must request" do
    expect(Monitors::Packs.names).to include("syrus_staging")
    expect(Monitors::Packs.fetch("syrus_staging", provider_matrix: { codex: [ "linux" ] })).to be_a(described_class)
    expect(pack.requirements).to eq(
      target_fields: %i[name base_url allowed_hosts repository_id],
      credentials: %i[staging_api github_api],
      provider_matrix: true
    )
  end

  it "imports one shared module and all seven validated monitors through the rule service" do
    result = rules.import_pack(pack, target: target_input, credentials: credentials)

    expect(result).to be_ok
    expect(result.value.modules.map(&:number)).to eq([ 1 ])
    expect(result.value.monitors.map(&:interval_minutes)).to eq([ 5, 5, 30, 60, 60, 120, 1_440 ])
    expect(result.value.monitors.map(&:alert_policy).uniq).to eq([ "alert_only" ])
    expect(result.value.monitors.find { |monitor| monitor.name.end_with?("direct Job to PR") }).to be_after_deploy
    expect(proofs.size).to eq(7)
    expect(proofs).to all(satisfy { |target, definition| target == result.value.target && rules.validate_definition(definition, target:).ok? })
  end

  it "builds one start and poll pair for every enabled provider and worker OS" do
    result = rules.import_pack(pack, target: target_input, credentials: credentials)
    probes = result.value.monitors.find { |monitor| monitor.name.end_with?("provider probes") }.definition.fetch("steps")

    expect(probes.map { |step| step["id"] }).to eq(%w[start_codex_linux wait_codex_linux start_codex_macos wait_codex_macos])
    expect(probes.values_at(0, 2).map { |step| step.dig("config", "body", "provider_probe") }).to eq([
      { "provider" => "codex", "worker_os" => "linux" }, { "provider" => "codex", "worker_os" => "macos" }
    ])
  end

  it "puts PR closing and branch deletion in teardown" do
    result = rules.import_pack(pack, target: target_input, credentials: credentials)
    direct = result.value.monitors.find { |monitor| monitor.name.end_with?("direct Job to PR") }.definition

    expect(direct.fetch("teardown").sole.dig("config", "export")).to eq("cleanupDirectJob")
    source = result.value.modules.sole.source
    expect(source).to include('"PATCH"', 'state: "closed"', '"DELETE"', "git/refs/heads")
    expect(source).to include("ctx.run.id % providers.length", "agent_provider: provider")
  end

  it "refuses missing inputs and unsupported probe coordinates before saving anything" do
    invalid = described_class.new(provider_matrix: { "Missing!" => [ "plan9" ] })
    result = rules.import_pack(invalid, target: target_input.except(:base_url), credentials: {})

    expect(result.codes).to contain_exactly(:pack_target_field_required, :pack_credential_required, :pack_credential_required, :pack_provider_invalid, :pack_worker_os_invalid)
    expect(Monitors::Target.count).to eq(0)
    expect(Monitors::Monitor.count).to eq(0)
  end

  it "rolls back the target and module when any monitor lacks a passing dry run" do
    rejecting = Monitors::RuleService.new(credential_lookup: found_credentials, dry_run_proof: ->(**) { Monitors::Refusal.new(:dry_run_required, latest: "none") })

    expect(rejecting.import_pack(pack, target: target_input, credentials: credentials).codes).to eq([ :dry_run_required ])
    expect(Monitors::Target.count).to eq(0)
    expect(Monitors::SharedModule.count).to eq(0)
    expect(Monitors::Monitor.count).to eq(0)
  end

  it "passes a dry run of every definition against stubbed Syrus and GitHub responses" do
    imported = rules.import_pack(pack, target: target_input, credentials: credentials).value
    executor_path = File.expand_path("../../fixtures/syrus_staging_pack_executors.mjs", __dir__)
    core_before = core_work_counts

    runs = imported.monitors.map do |monitor|
      run = rules.dry_run(monitor.definition, target: imported.target).value
      Monitors::RunChannel.new(run, worker_hostname: "worker-1", env: { "MONITORS_RUNNER_EXECUTORS" => executor_path }).call
      run.reload
    end

    expect(runs).to all(be_passed)
    expect(runs).to all(satisfy { |run| run.monitor_id.nil? })
    expect(core_work_counts).to eq(core_before)
  end

  it "executes direct-Job teardown after a failed main step" do
    imported = rules.import_pack(pack, target: target_input, credentials: credentials).value
    direct = imported.monitors.find { |monitor| monitor.name.end_with?("direct Job to PR") }
    run = rules.dry_run(direct.definition, target: imported.target).value
    executor_path = File.expand_path("../../fixtures/syrus_staging_pack_executors.mjs", __dir__)

    Monitors::RunChannel.new(run, worker_hostname: "worker-1", env: { "MONITORS_RUNNER_EXECUTORS" => executor_path, "PACK_FAIL_DIRECT" => "1" }).call

    expect(run.reload).to be_failed
    expect(run.step_results.find_by!(step_id: "direct_job_cleanup")).to have_attributes(phase: "teardown", outcome: "passed")
  end
end
