module Actions
  module Providers
    class Access
      KEY = "access"
      REQUESTS = %w[approveOnce deny dismiss similar draft previewRule applyRule].freeze
      RULES = %w[editRule revokeRule].freeze
      ACCOUNTS = %w[editAccount removeAccount testAccount].freeze
      ROUTING = %w[editRouting deleteRouting].freeze

      def self.discover(context) = new(context).discover
      def self.lookup(key, query, context) = new(context).lookup(key, query)
      def self.access_version(_user) = Syrus::PluginRegistry.providers_for(:approval_provider).map(&:provider_key).sort

      def initialize(context)
        @context = context
        @user = context.user
      end

      def discover
        keys = %w[newRule previewProfile applyProfile preset previewBulk applyBulk preferences addAccount]
        keys << "startingProfile" unless user.first_run_setup_complete?
        keys << "delegate" if self.class.access_version(user).any?
        keys << "revokeDelegation" if delegations.exists?
        keys.concat(RULES) if rules.exists?
        keys.concat(ACCOUNTS) if accounts.exists?
        keys.concat(request_commands)
        keys << "review" if selected_requests?
        keys.concat(%w[explain addRouting reorder] + ROUTING) if routing
        keys.index_with(true)
      end

      def lookup(key, query)
        if REQUESTS.include?(key)
          choices(requests.preload(:origin, authorization_items: :prerequisites), query, "permission_request", %i[purpose action]) do |request|
            next unless eligible_request?(request, key)

            request.purpose.presence || request.action
          end
        elsif RULES.include?(key)
          choices(rules, query, "permission_rule", %i[capability operation policy]) { |rule| [ rule.capability, rule.operation, rule.policy ].compact.join(" · ") }
        elsif key == "revokeDelegation"
          choices(delegations, query, "delegation", %i[provider_key capability]) { |row| "#{row.provider_key} · #{row.capability}" }
        elsif ACCOUNTS.include?(key)
          candidates = matching(accounts, query, %i[label provider_key], :public_id).limit(context.limit).to_a
          referenced = key == "removeAccount" ? ProviderAccount.actively_referenced_ids(candidates) : []
          project(candidates, query, "provider_account", :public_id) { |row| row.display_label unless referenced.include?(row.id) }
        elsif ROUTING.include?(key) && routing
          choices(routing.order(:position), query, "routing_rule", %i[task_key action]) { |rule| rule.action["name"].presence || rule.task_key }
        else
          []
        end
      end

      private

      attr_reader :context, :user

      def requests
        ChatPendingAction.where(user:, request_kind: "authorization_request", state: "pending", non_actionable_at: nil)
      end

      def rules = Permissions::Management.new(user).rules.where(policy_layer: "agent")
      def accounts = user.provider_accounts.where(provider_key: User.agent_providers)
      def delegations = user.approval_provider_delegations.active

      def request_commands
        current = context.current
        return requests.exists? ? REQUESTS : [] unless current && current[:type] == "permission_request"

        request = requests.find_by(id: current[:id])
        return [] unless request && request.updated_at.iso8601(6) == current[:revision]

        REQUESTS.select { |key| eligible_request?(request, key) }
      end

      def selected_requests?
        targets = context.selection
        return false unless targets.any? && targets.all? { |row| row[:type] == "permission_request" }

        records = requests.where(id: targets.pluck(:id)).index_by { |row| row.id.to_s }
        targets.all? do |target|
          row = records[target[:id]]
          row && row.actionable? && row.updated_at.iso8601(6) == target[:revision] &&
            row.action != Permissions::PermissionRequest::ACTION && row.payload["tool_name"].blank?
        end
      end

      def eligible_request?(row, key)
        return false unless row.actionable?
        return true if key == "dismiss"

        items = row.authorization_items
        return false if items.empty? || !items.all?(&:pending?)
        return true if key == "deny"
        if key == "approveOnce"
          return row.action != Permissions::PermissionRequest::ACTION && items.all? { |item| item.requested_durations.include?("invocation") }
        end

        return false unless items.one?
        return false if row.action == Permissions::PermissionRequest::ACTION && key != "similar"

        # The selected request's presenter builds the full, policy-checked
        # previews. Lookup only needs the registered operation and lifetimes.
        item = items.first
        decision = Permissions::SmartDecision.new(request: row, item:, user:)
        return false unless decision.supported?

        @descriptors ||= Permissions::Catalog.descriptors.index_by { |entry| [ entry.capability, entry.operation ] }
        descriptor = @descriptors[[ item.versioned_capability, item.versioned_operation ]]
        return false unless descriptor && descriptor.requestable_roles.include?(row.runtime_role)

        rank = Permissions::AuthorityGrant::Base::AUTONOMY_RANK
        Permissions::SmartDecision::CANDIDATES.any? do |duration|
          descriptor.authority_durations.include?(duration.to_sym) && decision.allows_duration?(duration) &&
            rank.fetch(duration.to_sym) <= rank.fetch(descriptor.maximum_autonomy)
        end
      end

      def routing
        target = context.focus
        return unless target && target[:type] == "provider_routing"

        kind, id = target[:id].split("/", 2)
        allowed = {
          "user" => -> { id == user.id.to_s },
          "job" => -> { (job = Job.visible_to(user).find_by(id:)) && JobPolicy.new(user, job).manage_execution? },
          "repository" => -> { (repo = Repository.find_by(id:)) && RepositoryPolicy.new(user, repo).update? }
        }
        ProviderRoutingRule.where(scope_type: kind, scope_id: id) if id&.match?(/\A\d+\z/) && allowed[kind]&.call
      end

      def matching(scope, query, fields, column)
        return scope if query.blank?
        return scope.where(column => query.delete_prefix("#")) if query.start_with?("#")

        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase, "!")}%"
        fields.map { |field| scope.where(scope.klass.arel_table[field].lower.matches(pattern, "!")) }
          .reduce(:or)
      end

      def choices(scope, query, type, fields, &label)
        project(matching(scope, query, fields, :id).limit(context.limit), query, type, :id, &label)
      end

      def project(records, query, type, column)
        exact = query.delete_prefix("#") if query.start_with?("#")
        records.filter_map do |row|
          break [] if context.cancelled?

          id = row.public_send(column).to_s
          label = yield(row)
          next unless label && (!exact || exact == id)

          choice_label = "##{id} · #{label}".truncate(256)
          { type:, id:, revision: row.updated_at.iso8601(6), label: choice_label } if choice_label.downcase.include?(query.downcase)
        end
      end
    end
  end
end
