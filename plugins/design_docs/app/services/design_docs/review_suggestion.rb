module DesignDocs
  class ReviewSuggestion
    class BlankCanonicalBody < StandardError; end

    Result = Data.define(:design_doc, :suggestion, :version, :applied)

    def self.accept(suggestion:, user:)
      new(suggestion: suggestion, user: user, decision: "accept").call
    end

    def self.reject(suggestion:, user:)
      new(suggestion: suggestion, user: user, decision: "reject").call
    end

    def initialize(suggestion:, user:, decision:)
      @suggestion = suggestion
      @user = user
      @decision = decision
    end

    def call
      raise Pundit::NotAuthorizedError unless DesignDocPolicy.new(user, design_doc).review?

      result = DesignDoc.transaction do
        design_doc.lock!
        suggestion.lock!
        raise ActiveRecord::RecordInvalid.new(suggestion) unless suggestion.state == "pending"
        if AnchorMarkers.strip(design_doc.markdown).blank?
          raise BlankCanonicalBody, "The design doc body is blank after removing hidden anchors. Restore nonblank content before reviewing suggestions."
        end

        next reject if decision == "reject"

        accept
      end

      changed = result.applied ? [ "suggestions", "markdown" ] : [ "suggestions" ]
      CommentBroadcaster.call(design_doc: result.design_doc, changed: changed)
      result
    end

    private

    attr_reader :suggestion, :user, :decision

    def design_doc
      suggestion.design_doc
    end

    def reject
      version = retire_reviewed_anchor!(
        anchor: suggestion.anchor,
        change_summary: suggestion.change_summary.presence || "Reject design doc suggestion"
      )
      suggestion.update!(state: "rejected", reviewed_at: Time.current, reviewed_by_user: user)
      NormalizeAnchorMarkers.call(design_doc: design_doc)
      Result.new(design_doc: design_doc.reload, suggestion: suggestion.reload, version: version, applied: false)
    end

    def accept
      anchor = suggestion.anchor
      return mark_conflict!("Suggestions can only be accepted for range anchors.") unless anchor.range?

      old_markdown = design_doc.markdown
      location = AnchorMarkers.refresh_anchor!(anchor, design_doc.markdown)
      return accept_unmarked_autosave_range(anchor, old_markdown) if location.status == "missing" && autosave_suggestion?
      return mark_conflict!("Anchor marker is #{location.status}.") if location.status.in?(%w[missing duplicated])
      return mark_stale!(location.selected_markdown.to_s) unless location.selected_markdown.to_s == suggestion.original_markdown.to_s

      next_markdown = AnchorMarkers.replace_range(
        markdown: design_doc.markdown,
        marker_id: anchor.marker_id,
        proposed_markdown: suggestion.proposed_markdown_value
      )
      return mark_conflict!("Anchor markers could not be re-applied.") if next_markdown.nil?
      ensure_visible_body!(next_markdown)

      design_doc.update!(markdown: next_markdown)
      version = design_doc.versions.create!(
        markdown: design_doc.markdown,
        version_number: next_version_number,
        actor_kind: "user",
        actor_user: user,
        change_summary: suggestion.change_summary.presence || "Accept design doc suggestion"
      )
      design_doc.update!(current_version: version)
      anchor.update!(
        status: "stale",
        stale_as_of_version: version,
        last_known_start_offset: location.start_offset,
        last_known_end_offset: location.start_offset + suggestion.proposed_markdown_value.length,
        prefix_context: location.prefix_context,
        suffix_context: location.suffix_context
      )
      suggestion.update!(state: "accepted", reviewed_at: Time.current, reviewed_by_user: user)
      refresh_active_anchors!(old_markdown: old_markdown, version: version, accepted_anchor: anchor)
      NormalizeAnchorMarkers.call(design_doc: design_doc)

      Result.new(design_doc: design_doc.reload, suggestion: suggestion.reload, version: version, applied: true)
    end

    # An autosave suggestion has no marker in the body. Mark its range in
    # place, then replace it as a marked range would be. Rebuilding the body
    # from the stripped text dropped every other anchor's marker, and each
    # pending suggestion elsewhere in the doc then went stale.
    def accept_unmarked_autosave_range(anchor, old_markdown)
      visible = AnchorMarkers.strip(design_doc.markdown)
      start_offset = anchor.last_known_start_offset || anchor.start_offset
      end_offset = anchor.last_known_end_offset || anchor.end_offset
      current_text = visible[start_offset...end_offset].to_s
      return mark_stale!(current_text) unless current_text == suggestion.original_markdown.to_s &&
        autosave_body_matches?(visible)

      marked = AnchorMarkers.insert(
        markdown: design_doc.markdown, marker_id: anchor.marker_id,
        start_offset: start_offset, end_offset: end_offset, anchor_kind: "range"
      )
      next_markdown = AnchorMarkers.replace_range(
        markdown: marked.markdown, marker_id: anchor.marker_id, proposed_markdown: suggestion.proposed_markdown_value
      )
      return mark_conflict!("Anchor markers could not be re-applied.") if next_markdown.nil?
      ensure_visible_body!(next_markdown)
      design_doc.update!(markdown: next_markdown)
      version = design_doc.versions.create!(
        markdown: design_doc.markdown,
        version_number: next_version_number,
        actor_kind: "user",
        actor_user: user,
        change_summary: suggestion.change_summary.presence || "Accept design doc suggestion"
      )
      design_doc.update!(current_version: version)
      anchor.update!(
        status: "stale",
        stale_as_of_version: version,
        last_known_start_offset: start_offset,
        last_known_end_offset: start_offset + suggestion.proposed_markdown_value.length
      )
      suggestion.update!(state: "accepted", reviewed_at: Time.current, reviewed_by_user: user)
      refresh_active_anchors!(old_markdown: old_markdown, version: version, accepted_anchor: anchor)
      NormalizeAnchorMarkers.call(design_doc: design_doc)

      Result.new(design_doc: design_doc.reload, suggestion: suggestion.reload, version: version, applied: true)
    end

    # An unmarked autosave range is located only by cached offsets. A changed
    # body can make that range consume adjacent text which, by coincidence,
    # reconstructs original_markdown. Bind it to the full visible body it was
    # created against; suggestions predating the digest fail closed.
    def autosave_body_matches?(visible)
      expected = suggestion.provenance&.fetch("autosave_body_sha256", nil)
      expected.present? && expected == Digest::SHA256.hexdigest(visible)
    end

    # Non-overlapping anchors keep their markers when a suggestion is
    # accepted, but edits before them can still shift their visible offsets.
    # Comment anchors may overlap a suggestion and lose a marker during the
    # replacement; preserve those only when their exact text remains unique.
    # A marker already missing before review cannot be safely followed and
    # must stale its anchor rather than letting cached offsets silently drift.
    def refresh_active_anchors!(old_markdown:, version:, accepted_anchor:)
      design_doc.anchors.where(status: "active").where.not(id: accepted_anchor.id).find_each do |candidate|
        location = AnchorMarkers.locate(markdown: design_doc.markdown, marker_id: candidate.marker_id, anchor_kind: candidate.anchor_kind)
        if location.status == "active"
          candidate.update!(
            last_known_start_offset: location.start_offset,
            last_known_end_offset: location.end_offset,
            prefix_context: location.prefix_context,
            suffix_context: location.suffix_context
          )
          next
        end

        before = AnchorMarkers.locate(markdown: old_markdown, marker_id: candidate.marker_id, anchor_kind: candidate.anchor_kind)
        if before.status == "active" && location.status == "missing" && !candidate.suggestions.where(state: "pending").exists?
          reproject_comment_anchor_or_mark_stale!(candidate, version)
          next
        end

        mark_anchor_stale!(candidate, version, location.status)
      end
    end

    def reproject_comment_anchor_or_mark_stale!(candidate, version)
      cleaned_markdown = AnchorMarkers.remove(
        markdown: design_doc.markdown,
        marker_id: candidate.marker_id,
        anchor_kind: candidate.anchor_kind
      )
      design_doc.update!(markdown: cleaned_markdown) if cleaned_markdown != design_doc.markdown

      selected = candidate.selected_markdown.to_s
      matches = AnchorMarkers.exact_matches(AnchorMarkers.strip(design_doc.markdown), selected)
      return mark_anchor_stale!(candidate, version, "missing") unless matches.one?

      inserted = AnchorMarkers.insert(
        markdown: design_doc.markdown,
        marker_id: candidate.marker_id,
        start_offset: matches.first,
        end_offset: matches.first + selected.length,
        anchor_kind: candidate.anchor_kind
      )
      design_doc.update!(markdown: inserted.markdown)
      candidate.update!(
        last_known_start_offset: inserted.start_offset,
        last_known_end_offset: inserted.end_offset,
        prefix_context: inserted.prefix_context,
        suffix_context: inserted.suffix_context
      )
    end

    def mark_anchor_stale!(candidate, version, marker_status)
      candidate.update!(status: "stale", stale_as_of_version: version)
      candidate.suggestions.where(state: "pending").find_each do |pending|
        pending.update!(
          state: "stale",
          reviewed_at: Time.current,
          reviewed_by_user: user,
          conflict_reason: "Anchor marker is #{marker_status}."
        )
      end
    end

    def autosave_suggestion?
      ActiveModel::Type::Boolean.new.cast(suggestion.provenance&.fetch("autosave", false))
    end

    def ensure_visible_body!(markdown)
      return if AnchorMarkers.strip(markdown).present?

      raise BlankCanonicalBody, "The suggestion would leave the design doc body blank. Restore nonblank content and retry the review."
    end

    def mark_conflict!(reason)
      version = retire_reviewed_anchor!(
        anchor: suggestion.anchor,
        change_summary: "Mark design doc suggestion conflicted"
      )
      suggestion.update!(state: "conflict", reviewed_at: Time.current, reviewed_by_user: user, conflict_reason: reason)
      NormalizeAnchorMarkers.call(design_doc: design_doc)
      Result.new(design_doc: design_doc.reload, suggestion: suggestion.reload, version: version, applied: false)
    end

    def mark_stale!(current_text)
      version = retire_reviewed_anchor!(
        anchor: suggestion.anchor,
        change_summary: "Mark design doc suggestion stale"
      )
      suggestion.update!(
        state: "stale",
        reviewed_at: Time.current,
        reviewed_by_user: user,
        conflict_reason: "Original text no longer matches anchor. Current text: #{current_text.inspect}"
      )
      NormalizeAnchorMarkers.call(design_doc: design_doc)
      Result.new(design_doc: design_doc.reload, suggestion: suggestion.reload, version: version, applied: false)
    end

    def retire_reviewed_anchor!(anchor:, change_summary:)
      return design_doc.current_version unless anchor

      next_markdown = AnchorMarkers.remove(
        markdown: design_doc.markdown,
        marker_id: anchor.marker_id,
        anchor_kind: anchor.anchor_kind
      )
      version = design_doc.current_version
      markers_removed = next_markdown != design_doc.markdown
      if markers_removed
        design_doc.update!(markdown: next_markdown)
        version = design_doc.versions.create!(
          markdown: design_doc.markdown,
          version_number: next_version_number,
          actor_kind: "user",
          actor_user: user,
          change_summary: change_summary
        )
        design_doc.update!(current_version: version)
      end

      if markers_removed || anchor.status == "active"
        anchor.update!(status: "stale", stale_as_of_version: version)
      end
      version
    end

    def next_version_number
      design_doc.versions.maximum(:version_number).to_i + 1
    end
  end
end
