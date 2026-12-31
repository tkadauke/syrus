module Incidents
  # Only fields shared with every incident reader belong here. In particular,
  # signed reviews also carry a target-specific decision and owner snapshot.
  class SearchDocument
    INTAKE = %w[symptoms environment cause abort_conditions rollback_plan success_criteria outcome].freeze
    RESPONSE = %w[summary hypotheses next_action intervention outcome verification risks].freeze
    ACTIONS = %w[update mitigate reactivate complete resolve reopen attach_evidence draft_review sign_off].freeze
    SEPARATOR = "\x1e"
    START = "\x01"
    FINISH = "\x02"

    attr_reader :record, :sections

    def self.build(records)
      docs = records.to_h { |record| [ record.id, new(record) ] }
      return docs if docs.empty?

      IncidentSlug.where(incident_id: docs.keys).order(:id).pluck(:incident_id, :slug).each do |id, slug|
        docs.fetch(id).add("", slug)
      end
      DecisionRequest.where(incident_id: docs.keys, action: ACTIONS).joins(:decision)
        .where(incident_decision_events: { outcome: %w[accepted recorded attached] })
        .order(:id).pluck(:incident_id, :action, :proposal, :evidence, "incident_decision_events.outcome").each do |id, action, proposal, evidence, outcome|
        review = %w[draft_review sign_off].include?(action)
        fields = review ? DecisionPolicy::Review::CONTENT : RESPONSE
        path = review ? "?review=1#timeline" : "#timeline"
        fields.each do |key|
          signed = outcome == "accepted" && action == "sign_off" && key == "lesson"
          docs.fetch(id).add(path, proposal[key], reason: ("signed_lesson" if signed))
        end
        docs.fetch(id).add(path, evidence)
      end
      FollowUp.where(incident_id: docs.keys, work_link_id: nil, chat_proposal_id: nil, repository_id: nil)
        .order(:id).pluck(:incident_id, :rationale).each do |id, rationale|
        docs.fetch(id).add("?work=1#timeline", rationale)
      end
      # A handover changes the lead in the same transaction. The incident's
      # after-commit refresh sees the new digest entry too.
      ParticipationEvent.where(incident_id: docs.keys, operation: "handover")
        .order(:id).pluck(:incident_id, :reason).each do |id, reason|
        docs.fetch(id).add("?digest=1#timeline", reason)
      end
      TimelineEntry.where(incident_id: docs.keys).where.not(body: nil).order(:id).pluck(:incident_id, :id, :body).each do |id, entry, body|
        docs.fetch(id).add("?entry=#{entry}#timeline", body)
      end
      docs
    end

    def initialize(record)
      @record = record
      @sections = []
      add("", record.display_id, record.title)
      add("", record.impact, reason: "symptom")
      add("", record.objective)
      INTAKE.each { |key| add("", record.intake.to_h[key], reason: ("symptom" if key == "symptoms")) }
    end

    def add(path, *values, reason: nil)
      values.compact_blank.each do |value|
        sections << [ path, SharedText.redact(value).tr("\x00\x01\x02\x1e", " "), reason ]
      end
    end

    def body = sections.map { |_, text| text }.join(SEPARATOR)
    def revision = Digest::SHA256.hexdigest(sections.to_json)

    # Compare the actual indexed text, including section boundaries, before
    # using any match. A stale index must not supply even a ranking signal.
    def match(highlighted, query)
      return unless highlighted.delete(START + FINISH) == body

      parts = highlighted.split(SEPARATOR)
      positions = parts.each_index.select { |index| parts[index].include?(START) }
      position = positions.find { |index| sections[index][1].casecmp?(query) && sections[index][0].empty? } ||
        positions.find { |index| sections[index][2] == "signed_lesson" } || positions.first
      return unless position

      path, text, reason = sections.fetch(position)
      offset = parts[position].index(START)
      left = [ offset - 60, 0 ].max
      excerpt = text[left, 180]
      exact = sections.any? { |suffix, value| suffix.empty? && value.casecmp?(query) }
      { incident_id: record.id, revision: revision, suffix: path, reason: reason,
        snippet: "#{left.positive? ? '…' : ''}#{excerpt}#{left + excerpt.size < text.size ? '…' : ''}",
        priority: exact ? -1 : 0, rank: -highlighted.count(START) }
    end
  end
end
