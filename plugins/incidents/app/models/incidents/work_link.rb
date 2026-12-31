module Incidents
  class WorkLink < Syrus::Host::Record
    self.table_name = "incident_work_links"
    belongs_to :incident
    scope :active, -> { where(removed_at: nil) }

    CHANGE = %w[introduced investigated mitigated fixed prevents].freeze
    EVIDENCE = %w[detected verified_recovery].freeze
    CAUSES = %w[primary introduced].freeze
    RELATIONS = {
      "job" => [ "primary", *CHANGE ], "epic" => CHANGE, "pr" => CHANGE, "commit" => CHANGE, "deploy" => CHANGE,
      "failure" => EVIDENCE, "workflow" => EVIDENCE, "run" => EVIDENCE, "url" => EVIDENCE, "log" => EVIDENCE,
      "doc" => %w[explains proposes_prevention guides_recovery],
      "repository" => %w[affected implicated], "path" => %w[affected implicated], "component" => %w[affected implicated],
      "incident" => %w[duplicate_of recurred_from related_to occurred_during]
    }.transform_values { |values| values + [ "evidence" ] }.freeze

    def self.for_target(type, refs)
      active.where(target_type: type, target_key: Array(refs).map { |ref| Digest::SHA256.hexdigest(ref) })
    end
  end
end
