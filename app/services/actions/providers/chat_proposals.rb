module Actions
  module Providers
    class ChatProposals
      KEY = "chat_proposals"
      Stale = Syrus::Host::Actions::Stale
      PROPOSALS = %w[edit_proposal confirm_proposal reject_proposal].freeze
      GROUPS = %w[confirm_group reject_group delete_group].freeze
      PENDING = %w[edit_pending delete_pending confirm_pending withdraw].freeze
      # Registry construction loads the chat tool classes and installs their
      # authorization wrappers. Keep that outside the bounded discovery read.
      McpToolRegistry.entries(surface: :chat)

      # Bare Epics are retired. Only a bundle can create an Epic proposal.
      TOOLS = {
        "propose_job" => Mcp::Tools::ProposeJobTool,
        "propose_bundle" => Mcp::Tools::ProposeEpicWithJobsTool,
        "update_context" => Mcp::Tools::UpdatePinnedContextTool,
        "remove_context" => Mcp::Tools::RemovePinnedContextTool,
        "withdraw" => Mcp::Tools::WithdrawPendingActionTool,
        "coding_job" => Mcp::Tools::CreateCodingJobTool
      }.freeze

      def self.for_context(context)
        target = context.current
        return unless target && target[:type] == "chat" && !Current.delegated_repository_ids

        chat = context.user.accessible_chat_sessions.active.find_by(id: target[:id])
        return unless chat && chat.id.to_s == target[:id] && chat.user == context.user
        return unless chat.entity_revision.to_s == target[:revision]

        new(chat)
      end

      def self.discover(context)
        for_context(context)&.commands(context) || {}
      end

      def self.lookup(key, query, context)
        for_context(context)&.choices(key, query, context) || []
      end

      attr_reader :chat

      def initialize(chat)
        @chat = chat
      end

      def commands(context)
        rows = {}
        if proposals.exists?
          rows["edit_proposal"] = rows["reject_proposal"] = true
          if candidates("confirm_proposal").any? { |item| confirmable?(item) }
            rows["confirm_proposal"] = true
            rows["create_batch"] = batch_availability
          end
        end
        TOOLS.each_key do |key|
          break if context.cancelled?
          next if key == "withdraw" || !permitted?(key)

          rows[key] = availability(key)
        end
        (GROUPS + PENDING).each do |key|
          break if context.cancelled?
          rows[key] = true if candidates(key).any? { |item| eligible?(key, item) }
        end
        rows
      end

      def choices(key, query, context)
        return [] unless (PROPOSALS + GROUPS + PENDING).include?(key)

        scope = candidates(key)
        if query.present?
          columns = if PROPOSALS.include?(key)
            %w[title slug]
          elsif GROUPS.include?(key)
            %w[reason]
          else
            %w[action action_type reason]
          end
          scope = scope.where(columns.map { |field| "#{field} LIKE :q" }.join(" OR "), q: "%#{ApplicationRecord.sanitize_sql_like(query)}%")
        end
        scope.filter_map do |item|
          next if context.cancelled? || !eligible?(key, item)

          identity(item).merge(label: label(item).truncate(256))
        end
      end

      def resolve!(key, target, lock: false)
        if (PROPOSALS + GROUPS + PENDING).include?(key)
          item = candidates(key).lock(lock).find(target[:id])
          raise Stale unless eligible?(key, item) && identity(item, lock:) == target

          item
        else
          raise Stale unless target == { type: "chat", id: chat.id.to_s, revision: chat.entity_revision.to_s }
          allowed = key == "create_batch" ? batch_availability == true : permitted?(key) && availability(key) == true
          raise Stale unless allowed

          chat
        end
      end

      def proposals
        chat.proposals.proposed.where(parent_proposal_id: nil, repository_id: writable.select(:id))
      end

      def confirmable?(proposal)
        return false if proposal.epic_bundle? && proposal.child_proposals.none?(&:proposed?)

        confirmation = @confirmation ||= ChatProposalConfirmation.new(user: chat.user, route_to_backlog: nil, start: false)
        confirmation.permitted?(proposal)
      end

      def batch_review(lock: false)
        cards = proposals.order(:id).limit(500).lock(lock).to_a
        ChatProposalBatchReview.new(cards, lock:) do |roots, children|
          blocked = ChatProposalConfirmation.blocked_job_ids(roots, chat)
          roots.select do |card|
            if card.epic_bundle?
              children.fetch(card.id, []).any?(&:proposed?) && !(chat.user.product_owner? && card.target_epic_id)
            else
              !blocked.include?(card.id)
            end
          end
        end
      end

      def repositories(key)
        key == "coding_job" ? writable.where(id: chat.user.repositories.select(:id)) : writable
      end

      def identity(item, lock: false)
        members = if item.is_a?(PendingActionGroup)
          item.chat_pending_actions
        elsif item.is_a?(ChatProposal)
          item.child_proposals
        end
        versions = members&.then do |records|
          rows = lock ? records.order(:id).lock : records
          rows.pluck(:id, :updated_at, :state).sort_by(&:first)
        end
        { type: item.model_name.singular, id: item.id.to_s,
          revision: Digest::SHA256.hexdigest([ item.cache_key_with_version, versions&.map { |id, time, state| [ id, time.to_r.to_s, state ] } ].to_json) }
      end

      # Confirmation may also file upstream drafts. Invalidate the review if
      # those cards change, even when the selected card itself is untouched.
      def snapshot(key)
        version = if %w[confirm_proposal create_batch].include?(key)
          chat.proposals.proposed.order(:id).pluck(:id, :updated_at).map { |id, time| [ id, time.to_r.to_s ] }
        elsif %w[propose_job propose_bundle].include?(key)
          chat.proposals.maximum(:id)
        end
        Digest::SHA256.hexdigest([ chat.cache_key_with_version, chat.entity_revision, version ].to_json)
      end

      private

      def writable
        Repository.accessible_to(chat.user).active.merge(Repository.writable_by(chat.user))
      end

      def permitted?(key)
        tool = TOOLS[key]
        return false unless tool

        context = @context ||= McpToolContext.from_chat_session(chat)
        return false if context.agent_actor || context.owner_chat != chat || !McpToolRegistry.tool_permitted?(context, tool)

        entry = McpToolRegistry.entries(surface: :chat).find { |candidate| candidate.tool == tool }
        return true if entry.ungated || entry.descriptor.essential?

        # Discovery must never audit a decision, spend a lease or open a request.
        selector = PermissionRule::SUBJECT_SELECTORS.find { |_, metadata| metadata[:role] == context.role }&.first
        decision = Permissions::Management.new(chat.user).explain(
          descriptor: entry.descriptor, role: context.role, resource_scope: entry.descriptor.resource_scope_for({}), arguments: {},
          context: { role: context.role, chat_session_id: chat.id, subject_repository_id: context.repository&.id,
            subject_selector_type: selector }.compact
        )
        !decision.deny?
      rescue Permissions::RulesUnavailable
        false
      end

      def batch_availability
        proposals.limit(501).count > 500 ? I18n.t("api.chats.errors.invalid_batch") : true
      end

      def availability(key)
        if key == "remove_context" && chat.pinned_context.blank?
          I18n.t("chat_actions.no_context")
        elsif key == "coding_job" && Job.exists?(linked_chat_id: chat.id, state: "coding")
          I18n.t("chat_actions.linked")
        elsif %w[propose_job propose_bundle coding_job].include?(key) && !repositories(key).exists?
          I18n.t("chat_actions.no_repository")
        else
          true
        end
      end

      def candidates(key)
        scope = if PROPOSALS.include?(key)
          proposals.includes(:child_proposals)
        elsif GROUPS.include?(key)
          states = key == "delete_group" ? %w[confirmed rejected] : %w[pending]
          chat.pending_action_groups.where(user: chat.user, dismissed_at: nil, state: states).includes(:chat_pending_actions)
        else
          states = %w[delete_pending withdraw].include?(key) ? %w[pending queued] : %w[pending]
          chat.pending_actions.where(user: chat.user, pending_action_group_id: nil, dismissed_at: nil, state: states)
        end
        scope.order(id: :desc).limit(Catalog::MAX)
      end

      def eligible?(key, item)
        return key != "confirm_proposal" || confirmable?(item) if PROPOSALS.include?(key)
        if GROUPS.include?(key)
          return item.visible_in_chat_payload? && item.chat_pending_actions.any? &&
            item.chat_pending_actions.all? { |member| member.chat_session_id == chat.id && available_action?(member) }
        end
        return false unless available_action?(item)
        return permitted?(key) if key == "withdraw"
        return true unless key == "edit_pending"

        handler = PendingActions.for(item.action.presence || item.action_type)
        handler.respond_to?(:editable_about?) && handler.editable_about?
      end

      def available_action?(item)
        return false unless item.user_id == chat.user.id && item.legacy_action?
        if item.repository_id
          @repository_access ||= {}
          @repository_access[item.repository_id] = writable.exists?(item.repository_id) unless @repository_access.key?(item.repository_id)
          return false unless @repository_access[item.repository_id]
        end

        action = item.action.presence || item.action_type
        return false unless PendingActions.registered?(action)

        return false if PendingActions.for(action).admin_only? && !chat.user.admin?

        @enabled_actions ||= {}
        @enabled_actions.fetch(action) do
          owner = PendingActions.owning_plugin(action)
          @enabled_actions[action] = !owner || Syrus::PluginRegistry.all_plugins.any? { |plugin| plugin.name.to_s == owner && plugin.enabled? }
        end
      end

      def label(item)
        return "#{item.slug} · #{item.title}" if item.is_a?(ChatProposal)
        return item.reason.presence || item.chat_pending_actions.map { |member| App::Presentation.pending_action_label(member) }.join(", ") if item.is_a?(PendingActionGroup)

        [ App::Presentation.pending_action_label(item), item.reason ].compact_blank.join(" · ")
      end
    end
  end
end
