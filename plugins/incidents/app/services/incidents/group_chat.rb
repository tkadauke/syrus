module Incidents
  class GroupChat < Timeline
    def status
      link = ChatLink.find_by(incident: @incident)
      if link
        chat = groups.find(link.group_id)
        return { group_id: chat.id, title: chat.title }
      end

      { groups: groups.order(id: :desc).pluck(:id, :title),
        members: Syrus::Host::UserRecord.where(id: @policy.audience.last).where.not(id: @user.id).order(:name).pluck(:id, :name) }
    end

    def connect(idempotency_key:, group_id: nil, member_id: nil)
      raise Decisions::Invalid unless idempotency_key.is_a?(String) && idempotency_key.present? && idempotency_key.bytesize <= 200
      ids = [ group_id, member_id ].compact
      raise Decisions::Invalid unless ids.size == 1 && ids.first.is_a?(Integer) && ids.first.positive?

      raise Decisions::Forbidden if @agent && group_id && @actor[:chat_session_id] != group_id

      key = Digest::SHA256.hexdigest([ @actor, idempotency_key, group_id, member_id ].to_json)
      with_write_access do
        if (link = ChatLink.find_by(incident: @incident))
          raise Decisions::Conflict unless link.request_key == key
          next { group_id: groups.find(link.group_id).id }
        end

        chat = group_id ? groups.lock.find(group_id) : create_group(member_id)
        ChatLink.create!(incident: @incident, group_id: chat.id, request_key: key, **@actor)
        { group_id: chat.id }
      end
    end

    def choices(before: nil)
      chat = linked_group
      rows = messages(chat).order(id: :desc)
      rows = rows.where(id: ...before) if before
      page = rows.preload(:chat_file_attachments).limit(TimelinePage::LIMIT + 1).to_a
      cursor = page[TimelinePage::LIMIT - 1].id if page.size > TimelinePage::LIMIT
      items = page.first(TimelinePage::LIMIT).map do |row|
        images = row.chat_file_attachments.filter_map do |attachment|
          [ attachment.id, attachment.name ] if attachment.chat_session_id == chat.id && attachment.mime_type.start_with?("image/")
        end
        { id: row.id, excerpt: SharedText.redact(row.preview_text), images: images }
      end
      { next_before: cursor, messages: items }
    end

    def selectable?(message_id, attachment_id)
      chat = linked_group
      row = messages(chat).find(message_id)
      return row.extract_text_from_content.present? unless attachment_id

      row.chat_file_attachments.where(chat_session_id: chat.id, id: attachment_id).where("mime_type LIKE ?", "image/%").exists?
    end

    def preview(message_id:, attachment_id: nil)
      chat = linked_group
      # Agents can preview only inside the source conversation.
      raise Decisions::Forbidden if @agent && @actor[:chat_session_id] != chat.id

      item, file = selection(chat, message_id, attachment_id)
      item[:image] = "data:#{file.type};base64,#{Base64.strict_encode64(file.bytes)}" if file
      item
    end

    def promote(message_id:, revision:, confirmed:, attachment_id: nil)
      raise Decisions::Forbidden if @agent || confirmed != true || Decisions.human! != @user
      raise Decisions::Invalid unless revision.is_a?(String) && revision.present?

      with_write_access do
        chat = linked_group(lock: true)
        item, file = selection(chat, message_id, attachment_id, lock: true)
        raise Decisions::Conflict unless revision == item[:revision]

        prior = entries.find_by(promotion_revision: revision)
        next { entry_id: prior.id } if prior

        entry = entries.create!(**@actor, body: item[:body], occurred_at: Time.current, created_at: Time.current,
          promotion_revision: revision)
        if file
          file.stage do |blob|
            Upload.create!(timeline_entry: entry, file: blob, upload_key: revision,
              fingerprint: Digest::SHA256.hexdigest(file.bytes))
          end
        end
        { entry_id: entry.id }
      end
    end

    private

    def groups = Syrus::Host::ChatSessions.groups_for(@user)

    def create_group(member_id)
      raise Decisions::Invalid if member_id == @user.id || !@policy.audience.last.include?(member_id)

      member = Syrus::Host::UserRecord.find(member_id)
      Syrus::Host::ChatSessions.create_group!(owner: @user, member: member)
    end

    def linked_group(lock: false)
      link = ChatLink.find_by!(incident: @incident)
      groups.lock(lock).find(link.group_id)
    end

    def messages(chat)
      chat.messages.active.where(role: "user", sidechain: false, chat_scoped_event_id: nil).where.not(sender_user_id: nil)
    end

    def selection(chat, message_id, attachment_id, lock: false)
      raise Decisions::Invalid unless message_id.is_a?(Integer) && (attachment_id.nil? || attachment_id.is_a?(Integer))

      members = chat.chat_participants.order(:user_id).lock(lock).pluck(:user_id)
      raise Decisions::Forbidden unless members.include?(@user.id)

      row = messages(chat).lock(lock).find(message_id)
      audience = @policy.audience
      author = row.sender_user || raise(ActiveRecord::RecordNotFound)
      source = "CHAT-#{chat.id} · ##{row.id} · #{author.display_name} (#{author.id}) · #{row.created_at.utc.iso8601}"
      file = screenshot(row, attachment_id, lock) if attachment_id
      source += " · ##{attachment_id}" if file
      content = file ? file.name : row.extract_text_from_content
      raise Decisions::Invalid if content.blank?

      body = clean("#{source}\n\n#{content}")
      revision = Digest::SHA256.hexdigest([ @actor, @incident.id, audience, members, body, attachment_id,
        file && Digest::SHA256.hexdigest(file.bytes) ].to_json)
      item = { body: body, destination: @incident.display_id, readers: audience.last.size,
        outside_chat: (audience.last - members).size, revision: revision }
      [ item, file ]
    end

    def screenshot(row, id, lock)
      attachment = row.chat_file_attachments.where(chat_session_id: row.chat_session_id).lock(lock).find(id)
      blob = attachment.file.blob
      raise Decisions::Invalid unless blob && blob.image? && blob.byte_size <= MediaFile::LIMIT

      file = MediaFile.new(attachment.name, blob.download)
      raise Decisions::Invalid unless file.type.start_with?("image/")

      file
    rescue ActiveStorage::FileNotFoundError
      raise Decisions::Invalid
    end
  end
end
