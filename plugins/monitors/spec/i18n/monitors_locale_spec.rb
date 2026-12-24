require "rails_helper"
require "json"

RSpec.describe "Monitors frontend locales", type: :unit do
  let(:locale_root) { Rails.root.join("plugins/monitors/app/frontend/i18n/locales") }

  def locale(name) = JSON.parse(File.read(locale_root.join(name, "monitors.json")))

  def interpolation_tokens(value) = value.scan(/{{[^}]+}}/).sort

  it "keeps German and Latin keys and interpolation tokens aligned with English" do
    english = locale("en")

    %w[de la].each do |name|
      translated = locale(name)
      expect(translated.keys).to eq(english.keys), "#{name} keys differ"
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
end
