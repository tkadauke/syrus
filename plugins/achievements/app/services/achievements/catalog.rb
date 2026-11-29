module Achievements
  # Example fixtures exercise the registry and honors renderer contracts. They
  # are deliberately not the launch catalog, so every key remains under the
  # `example.` namespace and no production unlock semantics are introduced.
  module Catalog
    def self.definitions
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
  end
end
