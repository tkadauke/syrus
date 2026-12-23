module Monitors
  # Evidence kept for an investigation: a screenshot, a body or a log. The
  # content is redacted before it is stored.
  class Artifact < Syrus::Host::Record
    self.table_name = "monitors_artifacts"

    belongs_to :step_result, class_name: "Monitors::StepResult", inverse_of: :artifacts

    validates :kind, inclusion: { in: ->(_artifact) { ArtifactKinds.names } }
    validates :byte_size, numericality: { only_integer: true, less_than_or_equal_to: ArtifactKinds::MAX_BYTES }
    validate :content_matches_kind

    before_update { throw :abort }

    private

    def content_matches_kind
      kind_spec = ArtifactKinds.fetch(kind)
      return unless kind_spec

      if kind_spec.binary
        errors.add(:payload_blob, :blank) if payload_blob.nil?
        errors.add(:content, :present) unless content.nil?
      else
        errors.add(:content, :blank) if content.nil?
        errors.add(:payload_blob, :present) unless payload_blob.nil?
      end
    end
  end
end
