module OperatorBriefing
  class BriefingRevision < Syrus::Host::Record
    self.table_name = "operator_briefing_revisions"

    BLOCK_KINDS = %w[narrative chart image artifact link_card].freeze
    CHART_TYPES = %w[count_by_severity count_by_state].freeze
    MAX_DIVE_CANDIDATES = 5

    belongs_to :briefing, class_name: "OperatorBriefing::Briefing"
    belongs_to :generation_run, class_name: "Run", optional: true

    validates :revision_number, presence: true, numericality: { only_integer: true, greater_than: 0 }
    validates :revision_number, uniqueness: { scope: :briefing_id }
    validates :generated_at, presence: true
    validate :content_blocks_are_supported

    def self.latest_for(briefing_ids)
      return {} if briefing_ids.empty?

      maximums = BriefingRevision
        .where(briefing_id: briefing_ids)
        .select(:briefing_id, "MAX(revision_number) AS revision_number")
        .group(:briefing_id)
      BriefingRevision
        .joins("INNER JOIN (#{maximums.to_sql}) latest_operator_briefing_revisions " \
          "ON latest_operator_briefing_revisions.briefing_id = operator_briefing_revisions.briefing_id " \
          "AND latest_operator_briefing_revisions.revision_number = operator_briefing_revisions.revision_number")
        .index_by(&:briefing_id)
    end

    def content_blocks
      Array(super)
    end

    def append_block!(block)
      normalized = normalize_block(block)

      with_lock do
        update!(content_blocks: content_blocks + [ normalized ])
      end

      broadcast_block(normalized)
      normalized
    end

    private

    def content_blocks_are_supported
      content_blocks.each do |block|
        kind = block.respond_to?(:[]) ? block["kind"].presence || block[:kind] : nil
        errors.add(:content_blocks, "contains unsupported block kind #{kind.inspect}") unless BLOCK_KINDS.include?(kind.to_s)
      end
    end

    def normalize_block(block)
      hash = block.is_a?(Hash) ? block.deep_stringify_keys : {}
      hash.slice("kind", "payload").tap do |normalized|
        normalized["payload"] = normalized["payload"].is_a?(Hash) ? normalized["payload"] : {}
        normalized["payload"] = normalize_payload(normalized["kind"], normalized["payload"])
      end
    end

    def normalize_payload(kind, payload)
      BlockPayloadNormalizers::Base.for(kind).normalize(payload)
    end

    def broadcast_block(block)
      Syrus::Host::AppEvents.broadcast(
        user: briefing.owner_user,
        type: "operator_briefing.block_submitted",
        resource: "operator_briefing",
        id: briefing_id,
        changed: [ "revision.content_blocks" ],
        payload: {
          briefing_id: briefing_id,
          revision_id: id,
          revision_number: revision_number,
          block: block
        }
      )
    end
  end
end
