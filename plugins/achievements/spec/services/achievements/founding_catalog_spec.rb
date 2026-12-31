require "rails_helper"

RSpec.describe "Syrus Honors founding catalog" do
  CATALOG = [
    [ "honor.initium", "Initium", "Primum opus perfectum", "Complete your first successful Job.", :user, :bronze, "torch" ],
    [ "honor.caveat_inventum", "Caveat Inventum", "Bene animadvertisti", "Your feedback produced a follow-up that landed.", :user, :silver, "eye" ],
    [ "honor.decem_milia", "Decem Milia", "Opera decem milia", "The instance created its 10,000th Job.", :instance, :imperial, "x" ],
    [ "honor.architectus", "Architectus", "Ordo ex consilio", "Complete an Epic with at least 10 child Jobs.", :user, :gold, "arch" ],
    [ "honor.post_fata_resurgo", "Post Fata Resurgo", "Iterum ad victoriam", "Revive a failed Job and guide it to success.", :user, :silver, "phoenix" ],
    [ "honor.sine_macula", "Sine Macula", "Omnia prospere", "A large Epic completed without a failed Workflow.", :instance, :gold, "star" ],
    [ "honor.ianitor", "Ianitor", "Cento iudicia", "Approve 100 Jobs that subsequently land.", :user, :silver, "key" ],
    [ "honor.imperium_automatum", "Imperium Automatum", "Machina fidelis", "Recurring tasks you created produced 100 successful Jobs.", :user, :gold, "gear" ],
    [ "honor.genesis", "Genesis", "Ab initio", "The first Job entered the instance annals.", :instance, :bronze, "scroll" ],
    [ "honor.centuria", "Centuria", "Centum acta", "The instance created its 100th Job.", :instance, :silver, "c" ],
    [ "honor.mille", "Mille", "Mille passus", "The instance created its 1,000th Job.", :instance, :gold, "m" ],
    [ "honor.res_magnae", "Res Magnae", "Cento epica", "The instance raised its 100th Epic.", :instance, :gold, "temple" ],
    [ "honor.omnibus_horis", "Omnibus Horis", "Sine intermissione", "The instance landed work in every hour of the day.", :instance, :imperial, "sundial" ],
    [ "honor.sine_manu", "Sine Manu", "Machina operatur", "The first scheduled Job completed successfully.", :instance, :silver, "hourglass" ],
    [ "honor.nulla_petitio", "Nulla Petitio", "Sine precibus", "The first non-PR delivery completed successfully.", :instance, :silver, "branch" ],
    [ "honor.socii_admissi", "Socii Admissi", "Vires coniunctae", "The first third-party plugin was enabled.", :instance, :bronze, "shields" ]
  ].freeze

  def locales
    %w[en de la].to_h do |locale|
      path = Rails.root.join("plugins/achievements/app/frontend/i18n/locales", locale, "achievements.json")
      [ locale, JSON.parse(File.read(path)) ]
    end
  end

  it "matches every name, inscription, English description, scope, metal, and emblem exactly" do
    definitions = Achievements::Catalog.definitions.index_by(&:key)
    translations = locales

    founding_keys = CATALOG.map(&:first)
    expect(definitions.keys & founding_keys).to eq(founding_keys)
    definitions.each_value do |definition|
      expect(definition.presentation.fetch("glyph")).to be_present
      translations.each do |locale, translation|
        copy = translation.dig("honor", definition.key.delete_prefix("honor."))
        expect(copy).to include("title" => be_present, "inscription" => be_present, "description" => be_present),
          "Provide #{locale} copy for #{definition.key}"
      end
    end
    expect(definitions.keys.grep(/\Aexample\./)).to be_empty
    CATALOG.each do |key, title, inscription, description, scope, metal, glyph|
      definition = definitions.fetch(key)
      translation_key = key.delete_prefix("honor.")
      expect(definition).to have_attributes(scope:, rarity: metal)
      expect(definition.presentation.fetch("glyph")).to eq(glyph)
      expect(translations.fetch("en").dig("honor", translation_key)).to include(
        "title" => title, "inscription" => inscription, "description" => description
      )
      translations.each_value do |translation|
        expect(translation.dig("honor", translation_key)).to include("title" => title, "inscription" => inscription)
        expect(translation.dig("honor", translation_key, "description")).to be_present
      end
    end
  end
end
