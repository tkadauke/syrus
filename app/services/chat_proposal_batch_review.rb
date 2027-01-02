# Bind the displayed cards to the queue request and check each filing again
# inside its transaction. A batch can legitimately confirm a prerequisite
# before reaching a later item that depends on it.
class ChatProposalBatchReview
  attr_reader :cards, :versions, :children

  def initialize(cards, lock: false)
    ids = cards.map(&:id)
    members = ChatProposal.where(parent_proposal_id: ids).order(:child_position, :created_at, :id).lock(lock).to_a
    @children = members.group_by(&:parent_proposal_id)
    @cards = block_given? ? yield(cards, children) : cards
    edges = ChatProposalDependency.where(proposal_id: ids + members.map(&:id)).order(:depends_on_id).lock(lock)
      .pluck(:proposal_id, :depends_on_id).group_by(&:first)

    # Some bulk edits leave timestamps unchanged. Bind the actual stored
    # fields and dependency targets as well as the row version.
    version = ->(card) { [ card.attributes.sort, card.updated_at.to_r.to_s, edges[card.id] ] }
    @versions = @cards.to_h do |card|
      content = [ version.call(card), children.fetch(card.id, []).map(&version) ]
      [ card.id.to_s, Digest::SHA256.hexdigest(content.to_json) ]
    end
  end

  def digest
    Digest::SHA256.hexdigest(versions.to_json)
  end

  def self.verify!(proposal, versions, results)
    ids = proposal.epic_bundle? ? [ proposal.id ] : ChatProposalFiler.ordered_closure([ proposal ]).map(&:id)
    locked = ChatProposal.where(id: ids).order(:id).lock.to_a
    reviewed = locked.select { |card| card.proposed? || versions.key?(card.id.to_s) }
    reviewed.reject! do |card|
      card.confirmed? && results.any? { |row| row["proposal_id"] == card.id && !row["error"] }
    end
    current = new(reviewed, lock: true)
    return if locked.size == ids.size && current.versions.all? { |id, revision| versions[id] == revision }

    raise ArgumentError, I18n.t("chat_actions.stale")
  end
end
