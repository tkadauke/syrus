module Actions
  module Providers
    class Chat
      KEY = "chat"

      def self.discover(context)
        new(context).discover
      end

      def self.lookup(key, query, context)
        new(context).lookup(key, query)
      end

      def initialize(context)
        @context = context
        @user = context.user
        @chat = @user.accessible_chat_sessions.active.find_by(id: context.current[:id]) if context.current&.dig(:type) == "chat"
      end

      def discover
        rows = {}
        if @context.selection.one? && @context.selection.first[:type] == "selectedText" && job_access?
          rows["selectionJob"] = true
        end
        return rows unless @chat
        return rows if @chat.shared_with?(@user) && !@chat.chat_participants.exists?(user_id: @user.id)

        rows.merge!(%w[queue schedule addNote].index_with(true))
        if @context.focus&.dig(:type) == "chatMessage"
          message = @chat.active_messages.find_by(id: @context.focus[:id])
          if message&.bookmarkable?
            rows["bookmark"] = rows["branch"] = true
            rows[message.pins.exists? ? "unpin" : "pin"] = true if message.pinnable?
            rows["messageJob"] = true if job_access?
          end
        end
        if @chat.queued_messages.exists?
          rows["editQueued"] = rows["removeQueued"] = true
        end
        if @chat.scratchpad_items.exists?
          rows["editNote"] = rows["deleteNote"] = true
          rows["reorder"] = true if @chat.scratchpad_items.offset(1).exists?
        end
        rows["answer"] = true if questions.exists?
        if @chat.repository && RepositoryPolicy.new(@user, @chat.repository).write? && @chat.chat_shell_commands.running.exists?
          rows["stopShell"] = true
        end
        rows
      end

      def lookup(key, query)
        return [] unless @chat
        sources = {
          "editQueued" => :queued, "removeQueued" => :queued,
          "editNote" => :notes, "deleteNote" => :notes, "reorder" => :notes,
          "answer" => :questions, "stopShell" => :shell
        }
        source = sources[key]
        return [] unless source

        relation, label = {
          queued: [ @chat.queued_messages, ->(row) { row.text if row.visible_queued_draft? } ],
          notes: [ @chat.scratchpad_items, ->(row) { row.text } ],
          shell: [ @chat.chat_shell_commands.running, ->(row) { row.command if row.cancellable? } ],
          questions: [ questions, ->(row) { row.questions_payload.first&.fetch(:question, nil) } ]
        }.fetch(source)
        if query.match?(/\A#?\d+\z/)
          relation = relation.where(id: query.delete_prefix("#"))
        elsif query.present?
          column = { shell: :command, questions: :questions, queued: :content, notes: :content }.fetch(source)
          pattern = "%#{ApplicationRecord.sanitize_sql_like(query.downcase, "!")}%"
          relation = relation.where("LOWER(#{relation.klass.adapter_class.quote_column_name(column)}) LIKE ? ESCAPE '!'", pattern)
        end
        records = relation.limit(@context.limit).to_a
        ChatAttachmentRef.preload(records) if %i[queued notes].include?(source)
        records.filter_map do |row|
          break [] if @context.cancelled?
          text = label.call(row)
          next if text.nil?
          title = "##{row.id} #{text}".truncate(256)
          next unless "##{row.id} #{text}".downcase.include?(query.downcase)

          { type: source.to_s, id: row.id.to_s, revision: row.updated_at.utc.iso8601(6), label: title }
        end
      end

      private

      def questions
        scope = @chat.agent_questions.active
        @chat.user_id == @user.id ? scope : scope.where(response_chat_session_id: nil)
      end

      def job_access?
        Repository.accessible_to(@user).writable_by(@user).active.exists?
      end
    end
  end
end
