require "rails_helper"
require "json"

RSpec.describe "Monitors frontend locales", type: :unit do
  let(:locale_root) { Rails.root.join("plugins/monitors/app/frontend/i18n/locales") }

  def locale(name)
    JSON.parse(File.read(locale_root.join(name, "monitors.json")))
  end

  def interpolation_tokens(value)
    value.scan(/{{[^}]+}}/).sort
  end

  it "keeps locale keys, plural pairs, and interpolation tokens aligned with English" do
    english = locale("en")

    %w[de la].each do |name|
      translated = locale(name)
      expect(translated.keys).to eq(english.keys)
      english.each do |key, value|
        expect(interpolation_tokens(translated.fetch(key))).to eq(interpolation_tokens(value)), "#{name}.#{key}"
      end
      english.keys.grep(/_one\z/).each do |one_key|
        expect(translated).to have_key(one_key.sub(/_one\z/, "_other"))
      end
    end
  end

  it "has a label for every monitor state, run state, step outcome and trigger the API can send" do
    english = locale("en")

    Monitors::MonitorStatus::STATES.each { |state| expect(english).to have_key("state_#{state}") }
    Monitors::Run.aasm.states.map(&:name).each { |state| expect(english).to have_key("run_state_#{state}") }
    Monitors::Outcomes.names.each { |outcome| expect(english).to have_key("outcome_#{outcome}") }
    Monitors::Run::TRIGGERS.each { |trigger| expect(english).to have_key("trigger_#{trigger}") }
    Monitors::Outcomes::SKIP_REASONS.each { |reason| expect(english).to have_key("skip_reason_#{reason}") }
    (Monitors::Run::INTERRUPTION_REASONS + Monitors::Run::CANCELLATION_REASONS).each { |reason| expect(english).to have_key("reason_#{reason}") }
    Monitors::Outcomes::REGISTRY.values.flat_map(&:fields).uniq.each { |field| expect(english).to have_key("field_#{field}") }
    Monitors::ArtifactKinds.names.each { |kind| expect(english).to have_key("artifact_#{kind}").or(have_key("artifact_#{kind}_body")) }
  end

  it "uses the German register of the product: informal du and Lauf for run" do
    expect(locale("de").fetch("description")).to include("deiner")
    expect(locale("de").fetch("run_again")).to eq("Erneut ausführen")
    expect(locale("de").fetch("inspector_title")).to eq("{{name}} · Lauf {{id}}")
  end

  it "has the server-side API messages in every locale" do
    %i[en de la].each do |name|
      %w[admin_required run_not_repeatable not_found plugin_disabled].each do |key|
        expect(I18n.t("monitors.api.#{key}", locale: name, raise: true)).to be_present
      end
    end
  end
end
