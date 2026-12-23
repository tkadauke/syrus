require "rails_helper"
require "yaml"

RSpec.describe Monitors::Refusal do
  let(:locale_dir) { Rails.root.join("plugins/monitors/config/locales") }

  def locale(name) = YAML.load_file(locale_dir.join("#{name}.yml")).dig(name, "monitors")

  def placeholders(text) = text.scan(/%\{(\w+)\}/).flatten.uniq.sort

  it "carries a code, a path and the fields the code promises" do
    refusal = described_class.new(:variable_unresolved, path: [ "steps", 0, "config" ], name: "token")

    expect(refusal.code).to eq(:variable_unresolved)
    expect(refusal.path).to eq(%w[steps 0 config])
    expect(refusal.fields).to eq(name: "token")
    expect(refusal.to_h).to eq(code: :variable_unresolved, path: %w[steps 0 config], fields: { name: "token" })
  end

  it "refuses a code it does not know and a missing field" do
    expect { described_class.new(:made_up) }.to raise_error(ArgumentError, /unknown refusal code/)
    expect { described_class.new(:variable_unresolved, path: []) }.to raise_error(ArgumentError, /needs name/)
  end

  it "is equal to a refusal with the same code, path and fields" do
    first = described_class.new(:no_change)

    expect(first).to eq(described_class.new(:no_change))
    expect([ first, described_class.new(:no_change) ].uniq.size).to eq(1)
    expect(first).not_to eq(described_class.new(:definition_required))
  end

  it "translates into each locale with the path and fields" do
    refusal = described_class.new(:host_not_allowed, path: [ "steps", 1, "config", "url" ], host: "evil.example.net")

    expect(refusal.message(locale: :en)).to include("steps.1.config.url", "evil.example.net")
    expect(refusal.message(locale: :de)).to include("steps.1.config.url", "evil.example.net")
    expect(refusal.message(locale: :la)).to include("steps.1.config.url", "evil.example.net")
    expect(refusal.message(locale: :de)).not_to eq(refusal.message(locale: :en))
  end

  it "joins list fields and translates a record error's reason" do
    refusal = described_class.new(:config_field_not_allowed, path: [ "x" ], field: "method", allowed: %w[GET POST])
    expect(refusal.message(locale: :en)).to include("GET, POST")

    record = described_class.new(:record_invalid, path: [ "name" ], record: "target", attribute: "name", reason: "blank")
    expect(record.message(locale: :en)).to eq("target name: must be present.")
    expect(record.message(locale: :de)).to eq("target name: muss angegeben werden.")
  end

  describe "locale files" do
    %w[en de la].each do |name|
      it "have a message for every code in #{name}" do
        expect(locale(name)["refusals"].keys.map(&:to_sym)).to match_array(described_class::CODES.keys)
      end

      it "only interpolate fields that their code always carries in #{name}" do
        locale(name)["refusals"].each do |code, text|
          allowed = %w[path] + described_class::CODES.fetch(code.to_sym).map(&:to_s)
          expect(placeholders(text) - allowed).to be_empty, "#{name}.#{code} uses #{placeholders(text) - allowed}"
        end
      end

      it "keep the same placeholders as English in #{name}" do
        locale(name)["refusals"].each { |code, text| expect(placeholders(text)).to eq(placeholders(locale("en")["refusals"][code])), "#{name}.#{code}" }
      end
    end

    it "translate every record error type used by the models in all three locales" do
      expect(locale("de")["record_errors"].keys).to match_array(locale("en")["record_errors"].keys)
      expect(locale("la")["record_errors"].keys).to match_array(locale("en")["record_errors"].keys)
    end

    it "cover every error type the models can add" do
      used = Dir[Rails.root.join("plugins/monitors/app/models/**/*.rb")].flat_map do |path|
        File.read(path).scan(/errors\.add\(:\w+, :(\w+)/).flatten
      end.uniq

      expect(used - locale("en")["record_errors"].keys).to be_empty
    end
  end
end
