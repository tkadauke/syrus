require "rails_helper"
require_relative "../../support/monitor_definitions"

RSpec.describe "Monitor templates", :monitors do
  let(:target) { create_target(name: "template-target-#{SecureRandom.hex(3)}") }
  let(:rules) { service }
  let(:template_definition) do
    definition(health_step("config" => { "method" => "GET", "path" => "/tenants/{{tenant}}/health", "timeout_ms" => 5_000 }))
  end

  it "creates a template and a monitor from one row of variables" do
    created = rules.create_template(name: "Tenant health", definition: template_definition, variable_names: [ "tenant" ])
    expect(created).to be_ok

    monitor = rules.create_monitor_from_template(name: "Acme health", target: target, template: created.value.template, variables: { "tenant" => "acme" })
    expect(monitor).to be_ok
    expect(monitor.value.monitor).to have_attributes(template: created.value.template, template_variables: { "tenant" => "acme" })
    expect(monitor.value.version.definition.dig("steps", 0, "config", "path")).to eq("/tenants/acme/health")
  end

  it "refuses missing, unknown, undeclared and unused variables with typed codes" do
    bad_template = rules.create_template(name: "Bad", definition: template_definition, variable_names: [ "other" ])
    expect(bad_template.refusals.map(&:code)).to contain_exactly(:template_variable_undeclared, :template_variable_unused)

    template = rules.create_template(name: "Good", definition: template_definition, variable_names: [ "tenant" ]).value.template
    missing = rules.create_monitor_from_template(name: "Missing", target: target, template: template, variables: {})
    extra = rules.create_monitor_from_template(name: "Extra", target: target, template: template, variables: { "tenant" => "acme", "other" => "x" })
    expect(missing.refusals.map(&:code)).to eq([ :template_variable_missing ])
    expect(extra.refusals.map(&:code)).to eq([ :template_variable_unknown ])
  end

  it "propagates a template change as a new version of every derived monitor" do
    template = rules.create_template(name: "Many", definition: template_definition, variable_names: [ "tenant" ]).value.template
    first = rules.create_monitor_from_template(name: "One", target: target, template: template, variables: { "tenant" => "one" }).value.monitor
    second = rules.create_monitor_from_template(name: "Two", target: target, template: template, variables: { "tenant" => "two" }).value.monitor
    changed = Marshal.load(Marshal.dump(template_definition))
    changed["steps"][0]["config"]["path"] = "/accounts/{{tenant}}/health"

    outcome = rules.update_template(template, definition: changed, variable_names: [ "tenant" ])

    expect(outcome).to be_ok
    expect(template.reload.current_version.number).to eq(2)
    expect(first.reload.current_version).to have_attributes(number: 2, approval_state: "not_required")
    expect(second.reload.current_version.definition.dig("steps", 0, "config", "path")).to eq("/accounts/two/health")
  end

  it "propagates without requiring dry-run proofs for each rendered definition" do
    template = rules.create_template(name: "No proofs", definition: template_definition, variable_names: [ "tenant" ]).value.template
    monitor = rules.create_monitor_from_template(name: "Proofless", target: target, template: template, variables: { "tenant" => "one" }).value.monitor
    changed = Marshal.load(Marshal.dump(template_definition))
    changed["steps"][0]["config"]["path"] = "/accounts/{{tenant}}/health"
    proof_required = ->(**) { Monitors::Refusal.new(:dry_run_required, latest: "none") }
    production_rules = Monitors::RuleService.new(credential_lookup: found_credentials, dry_run_proof: proof_required)

    outcome = production_rules.update_template(template, definition: changed, variable_names: [ "tenant" ])

    expect(outcome).to be_ok
    expect(monitor.reload.current_version.definition.dig("steps", 0, "config", "path")).to eq("/accounts/one/health")
  end

  it "updates each monitor's variable row when template variables change" do
    template = rules.create_template(name: "Regions", definition: template_definition, variable_names: [ "tenant" ]).value.template
    monitor = rules.create_monitor_from_template(name: "Region one", target: target, template: template, variables: { "tenant" => "one" }).value.monitor
    changed = Marshal.load(Marshal.dump(template_definition))
    changed["steps"][0]["config"]["path"] = "/regions/{{region}}/health"

    outcome = rules.update_template(template, definition: changed, variable_names: [ "region" ], monitor_variables: { monitor.id.to_s => { "region" => "eu" } })

    expect(outcome).to be_ok
    expect(monitor.reload.template_variables).to eq("region" => "eu")
    expect(monitor.current_version.definition.dig("steps", 0, "config", "path")).to eq("/regions/eu/health")
  end

  it "updates one row without rejecting unchanged derived monitors" do
    template = rules.create_template(name: "Rows", definition: template_definition, variable_names: [ "tenant" ]).value.template
    changed = rules.create_monitor_from_template(name: "Changed row", target: target, template: template, variables: { "tenant" => "one" }).value.monitor
    unchanged = rules.create_monitor_from_template(name: "Unchanged row", target: target, template: template, variables: { "tenant" => "two" }).value.monitor

    outcome = rules.update_template(template, definition: template_definition, variable_names: [ "tenant" ], monitor_variables: { changed.id.to_s => { "tenant" => "new" }, unchanged.id.to_s => { "tenant" => "two" } })

    expect(outcome).to be_ok
    expect(changed.reload.current_version.definition.dig("steps", 0, "config", "path")).to eq("/tenants/new/health")
    expect(unchanged.reload.current_version.number).to eq(1)
  end

  it "prunes removed variables from existing monitor rows" do
    template = rules.create_template(name: "No tenant", definition: template_definition, variable_names: [ "tenant" ]).value.template
    monitor = rules.create_monitor_from_template(name: "Former tenant", target: target, template: template, variables: { "tenant" => "one" }).value.monitor
    changed = Marshal.load(Marshal.dump(template_definition))
    changed["steps"][0]["config"]["path"] = "/health"

    outcome = rules.update_template(template, definition: changed, variable_names: [])

    expect(outcome).to be_ok
    expect(monitor.reload.template_variables).to eq({})
  end

  it "localizes the requirement for variables to belong to a template" do
    monitor = Monitors::Monitor.new(name: "Detached", target: target, template_variables: { "tenant" => "one" })

    expect(monitor).not_to be_valid
    expect(monitor.errors.details[:template_variables]).to include(error: :template_required)
    %i[en de la].each do |locale|
      expect(I18n.t("monitors.record_errors.template_required", locale: locale)).not_to match(/translation missing/i)
    end
  end

  it "holds propagated monitor versions when the template loosens a check" do
    template = rules.create_template(name: "Strict", definition: template_definition, variable_names: [ "tenant" ]).value.template
    monitor = rules.create_monitor_from_template(name: "Strict one", target: target, template: template, variables: { "tenant" => "one" }).value.monitor
    loosened = Marshal.load(Marshal.dump(template_definition))
    loosened["steps"][0]["assertions"].reject! { |assertion| assertion["id"] == "fast" }

    outcome = rules.update_template(template, definition: loosened, variable_names: [ "tenant" ])

    expect(outcome).to be_ok
    expect(monitor.reload.current_version.number).to eq(1)
    pending = monitor.versions.order(:number).last
    expect(pending).to have_attributes(number: 2, approval_state: "pending", loosening: true)
  end
end
