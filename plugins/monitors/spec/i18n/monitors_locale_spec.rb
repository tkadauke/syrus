require "rails_helper"
require "json"

RSpec.describe "Monitors frontend locales", type: :unit do
  include FrontendLocaleHelpers

  let(:locale_root) { Rails.root.join("plugins/monitors/app/frontend/i18n/locales") }

  def locale(name) = locale_leaves(JSON.parse(File.read(locale_root.join(name, "monitors.json"))))

  def interpolation_tokens(value) = value.scan(/{{[^}]+}}/).sort

  it "keeps German and Latin keys and interpolation tokens aligned with English" do
    english = locale("en")

    %w[de la].each do |name|
      translated = locale(name)
      expect(translated.keys).to match_array(english.keys), "#{name} keys differ"
      english.each do |key, value|
        expect(interpolation_tokens(translated.fetch(key))).to eq(interpolation_tokens(value)), "#{name}.#{key}"
      end
    end
  end

  it "has copy for every monitor state, run state, step outcome, trigger and interruption reason" do
    english = locale("en")
    expected = Monitors::MonitorSummaries::STATES.map { |state| "monitor_state_#{state}" } +
      Monitors::Run::TRIGGERS.map { |trigger| "trigger_#{trigger}" } +
      Monitors::Run::INTERRUPTION_REASONS.map { |reason| "interruption_#{reason}" } +
      Monitors::Run::CANCELLATION_REASONS.map { |reason| "cancellation_#{reason}" } +
      %w[queued running passed failed cancelled interrupted].map { |state| "run_state_#{state}" } +
      (Monitors::Outcomes.names + [ "pending" ]).map { |outcome| "outcome_#{outcome}" } +
      Monitors::Outcomes::REGISTRY.values.flat_map(&:fields).uniq.map { |field| "field_#{field}" }

    expect(expected - english.keys).to eq([])
  end

  it "has copy for every kind of diff change and every history kind" do
    english = locale("en")
    diff_kinds = Monitors::Diff::LOOSENING_KINDS + %i[
      assertion_added assertion_changed step_added step_config_changed step_enabled step_disabled
      extracts_changed modules_changed variables_changed
    ]
    expected = diff_kinds.map { |kind| "change_#{kind}" } +
      Monitors::RunHistory::KINDS.map { |kind| "history_kind_#{kind}" } +
      Monitors::MonitorVersion::APPROVAL_STATES.excluding("not_required").map { |state| "approval_#{state}" } +
      Monitors::Monitor::ALERT_POLICIES.map { |policy| "alert_policy_#{policy}" } +
      Monitors::Monitor::PRODUCT_REGRESSION_HANDLING.map { |handling| "product_regression_#{handling}" }

    expect(expected - english.keys).to eq([])
  end
end
