require_dependency "achievements/evaluators/production"

module Achievements
  # The live founding catalog. Removed definitions are intentionally not kept
  # here: their persisted unlocks remain as internal history, while every
  # collection and reveal surface treats them as unknown.
  module Catalog
    # Identifies the set of Honors whose history was reconciled. Bump it when a
    # later catalog needs its own one-time reconciliation; the previous
    # version's marker stays completed and is never rerun.
    RECONCILIATION_VERSION = "founding-1".freeze

    def self.definitions = production

    def self.production
      [
        honor("honor.initium", :user, "job.closed", "Initium", :job, :landing, :bronze, "torch"),
        honor("honor.caveat_inventum", :user, "job.closed", "CaveatInventum", :job, :review, :silver, "eye"),
        honor("honor.decem_milia", :instance, "job.created", "DecemMilia", :job, :milestone, :imperial, "x"),
        honor("honor.architectus", :user, "epic.upserted", "Architectus", :epic, :milestone, :gold, "arch"),
        honor("honor.post_fata_resurgo", :user, "job.closed", "PostFataResurgo", :job, :work, :silver, "phoenix"),
        honor("honor.sine_macula", :instance, "epic.upserted", "SineMacula", :epic, :milestone, :gold, "star"),
        honor("honor.ianitor", :user, "job.closed", "Ianitor", :job, :review, :silver, "key"),
        honor("honor.imperium_automatum", :user, "job.closed", "ImperiumAutomatum", :job, :work, :gold, "gear"),
        honor("honor.genesis", :instance, "job.created", "FirstOccurrence", :job, :milestone, :bronze, "scroll"),
        honor("honor.centuria", :instance, "job.created", "Centuria", :job, :milestone, :silver, "c"),
        honor("honor.mille", :instance, "job.created", "Mille", :job, :milestone, :gold, "m"),
        honor("honor.res_magnae", :instance, "epic.created", "ResMagnae", :epic, :milestone, :gold, "temple"),
        honor("honor.omnibus_horis", :instance, "job.closed", "OmnibusHoris", :job, :landing, :imperial, "sundial"),
        honor("honor.sine_manu", :instance, "job.closed", "SineManu", :job, :work, :silver, "hourglass"),
        honor("honor.nulla_petitio", :instance, "job.closed", "NullaPetitio", :job, :landing, :silver, "branch"),
        honor("honor.socii_admissi", :instance, "plugin.enabled", "SociiAdmissi", :installation, :collaboration, :bronze, "shields")
      ]
    end

    def self.honor(key, scope, trigger, evaluator, subject, category, rarity, glyph)
      Definition.build(
        key:, scope:, trigger:, evaluator: "Achievements::Evaluators::#{evaluator}", subject_kinds: [ subject ],
        category:, rarity:,
        presentation: {
          title_key: "achievements:#{key}.title", description_key: "achievements:#{key}.description",
          inscription_key: "achievements:#{key}.inscription", glyph:
        }
      )
    end
    private_class_method :honor
  end
end
