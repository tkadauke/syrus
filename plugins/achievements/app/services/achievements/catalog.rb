require_dependency "achievements/evaluators/production"

module Achievements
  # Example fixtures exercise the registry and honors renderer contracts. They
  # are deliberately not the launch catalog, so every key remains under the
  # `example.` namespace and no production unlock semantics are introduced.
  module Catalog
    def self.definitions
      examples + production
    end

    def self.examples
      [
        Definition.build(
          key: "example.first_job_landed", scope: :user, trigger: "job.closed",
          evaluator: "Achievements::Evaluators::FirstOccurrence", subject_kinds: %i[job],
          category: :landing, rarity: :common,
          presentation: { title_key: "achievements:example.first_job_landed.title",
                          description_key: "achievements:example.first_job_landed.description",
                          inscription_key: "achievements:example.first_job_landed.inscription", glyph: "torch" }
        ),
        Definition.build(
          key: "example.first_epic_landed", scope: :instance, trigger: "epic.upserted",
          evaluator: "Achievements::Evaluators::FirstOccurrence", subject_kinds: %i[epic],
          category: :milestone, rarity: :rare,
          presentation: { title_key: "achievements:example.first_epic_landed.title",
                          description_key: "achievements:example.first_epic_landed.description",
                          inscription_key: "achievements:example.first_epic_landed.inscription", glyph: "arch" }
        ),
        Definition.build(
          key: "example.secret_milestone", scope: :instance, trigger: "job.closed",
          evaluator: "Achievements::Evaluators::Threshold", subject_kinds: %i[job epic],
          category: :milestone, rarity: :legendary, visibility: :hidden,
          presentation: { title_key: "achievements:example.secret_milestone.title",
                          inscription_key: "achievements:example.secret_milestone.inscription", glyph: "shields" }
        )
      ]
    end

    def self.production
      [
        honor("honor.genesis", :instance, "job.created", "FirstOccurrence", :job, :milestone, :common, "scroll"),
        honor("honor.centuria", :instance, "job.created", "Centuria", :job, :milestone, :uncommon, "c"),
        honor("honor.mille", :instance, "job.created", "Mille", :job, :milestone, :rare, "m"),
        honor("honor.decem_milia", :instance, "job.created", "DecemMilia", :job, :milestone, :legendary, "x"),
        honor("honor.res_magnae", :instance, "epic.created", "ResMagnae", :epic, :milestone, :rare, "temple"),
        honor("honor.omnibus_horis", :instance, "job.closed", "OmnibusHoris", :job, :landing, :legendary, "sundial"),
        honor("honor.sine_manu", :instance, "job.closed", "SineManu", :job, :work, :uncommon, "hourglass"),
        honor("honor.nulla_petitio", :instance, "job.closed", "NullaPetitio", :job, :landing, :uncommon, "branch"),
        honor("honor.socii_admissi", :instance, "plugin.enabled", "SociiAdmissi", :installation, :collaboration, :common, "shields"),
        honor("honor.sine_macula", :instance, "epic.upserted", "SineMacula", :epic, :milestone, :rare, "star"),
        honor("honor.initium", :user, "job.closed", "Initium", :job, :landing, :common, "torch"),
        honor("honor.caveat_inventum", :user, "job.closed", "CaveatInventum", :job, :review, :uncommon, "eye"),
        honor("honor.architectus", :user, "epic.upserted", "Architectus", :epic, :milestone, :rare, "arch"),
        honor("honor.post_fata_resurgo", :user, "job.closed", "PostFataResurgo", :job, :work, :uncommon, "phoenix"),
        honor("honor.ianitor", :user, "job.closed", "Ianitor", :job, :review, :uncommon, "key"),
        honor("honor.imperium_automatum", :user, "job.closed", "ImperiumAutomatum", :job, :work, :rare, "gear")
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
