module Mockups
  module PreviewActions
    KEY = "preview"

    def self.scope(user)
      Syrus::Host::PreviewPanelRecord.accessible_to(user).mockups.where(
        state: "open", chat_session_id: user.accessible_chat_sessions.active.select(:id)
      )
    end

    def self.editable(user)
      scope(user).where(chat_session_id: user.chat_participants.select(:chat_session_id))
    end

    def self.revision(panel, version)
      [ version, panel.current_version&.id, panel.updated_at.iso8601(6) ].join("/")
    end

    def self.resolve(context)
      focus = context.focus
      return unless focus && focus[:type] == "chat_preview"

      version = focus[:revision].split("/").first
      return unless version&.match?(/\A[1-9]\d{0,18}\z/)
      panel = scope(context.user).find_by(id: focus[:id])
      return unless panel && revision(panel, version) == focus[:revision] && panel.preview_panel_versions.exists?(id: version)

      [ panel, version ]
    end

    def self.discover(context)
      panel, version = resolve(context)
      return {} unless panel

      commands = %w[export copy switch mobile compare].index_with(true)
      if editable(context.user).exists?(id: panel.id)
        commands.merge!("rename" => true, "close" => true,
          "attach" => proposals(panel, version).exists? || I18n.t("mockups.no_proposal"))
      end
      commands
    end

    def self.proposals(panel, version)
      # Match the complete quoted media reference before limiting the picker.
      ref = Syrus::Host::ChatProposalRecord.sanitize_sql_like(%("preview_panel_version:#{version}"), "!")
      panel.chat_session.proposals.proposed.where(kind: "job").where(
        "media_ids IS NULL OR media_ids NOT LIKE ? ESCAPE '!'", "%#{ref}%"
      )
    end

    def self.lookup(key, query, context)
      panel, version = resolve(context)
      return [] unless panel && !context.cancelled?

      if key == "attach" && editable(context.user).exists?(id: panel.id)
        title = Syrus::Host::ChatProposalRecord.arel_table[:title]
        literal = Syrus::Host::ChatProposalRecord.sanitize_sql_like(query.strip, "!")
        proposals(panel, version).where(title.matches("%#{literal}%", "!")).order(id: :desc).limit(context.limit).map do |proposal|
          { type: "proposal", id: proposal.id.to_s, revision: proposal.updated_at.iso8601(6),
            label: "##{proposal.id} · #{proposal.title}".truncate(256) }
        end
      elsif %w[switch compare].include?(key)
        versions = panel.preview_panel_versions.where.not(id: version)
        term = query.strip.delete_prefix("v")
        versions = versions.where(id: term) if term.present?
        versions.limit(context.limit).map do |record|
          { type: "preview_version", id: record.id.to_s, revision: context.focus[:revision],
            label: "v#{record.id} · #{record.entry_file}".truncate(256) }
        end
      else
        []
      end
    end
  end
end
