module VideoWalkthroughs
  module RecordingActions
    KEY = "recordings"

    module_function

    def revision(record) = record.updated_at.utc.iso8601(6)

    def failures(user)
      Walkthrough.where(user:, state: "failed", chat_session_id: user.accessible_chat_sessions.active.select(:id))
    end

    def retryable?(record)
      record.analysis.present? || record.file.attached?
    end

    def discover(context)
      target = context.current
      return {} unless target

      if target[:type] == "walkthrough"
        record = failures(context.user).find_by(id: target[:id])
        return {} unless record && record.id.to_s == target[:id] && revision(record) == target[:revision]

        return { "retry" => retryable?(record) || I18n.t("video_walkthroughs.expired") }
      end

      return {} unless target[:type] == "chat" && context.user.accessible_chat_sessions.active.exists?(id: target[:id])

      rows = { "record" => true }
      records = failures(context.user).where(chat_session_id: target[:id])
      if records.exists?
        rows["retry"] = eligible_records(records).exists? || I18n.t("video_walkthroughs.expired")
      end
      rows
    end

    def eligible_records(records)
      records.left_joins(:file_attachment).where.not(analysis: nil).or(
        records.left_joins(:file_attachment).where.not(file_attachment: { id: nil })
      )
    end

    def lookup(key, query, context)
      return [] unless key == "retry" && context.current&.dig(:type) == "chat" && !context.cancelled?

      records = failures(context.user).where(chat_session_id: context.current[:id])
      literal = Walkthrough.sanitize_sql_like(query.strip.downcase, "!")
      records = records.where("LOWER(title) LIKE ? ESCAPE '!'", "%#{literal}%") if literal.present?
      eligible_records(records).with_attached_file.newest_first.limit(context.limit).filter_map do |record|
        next unless retryable?(record)

        { type: "walkthrough", id: record.id.to_s, revision: revision(record), label: "##{record.id} · #{record.display_title}".truncate(256) }
      end
    end
  end
end
