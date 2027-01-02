module Actions
  module Providers
    module ScopedSearch
      KEY = "scopedSearch"

      module_function

      def repositories(user)
        scope = Syrus::Plugin::Policy.filter_repositories(Repository.accessible_to(user), user:)
        return scope if user.github_token.present?

        # GithubClient.active_installation_for selects the membership override
        # before checking activity. Even a removed override blocks fallback.
        overrides = RepositoryMembership.where(user:).where.not(installation_id: nil)
        active = Installation.active.select(:id)
        membership = scope.where(id: overrides.where(installation_id: active).select(:repository_id))
        fallback = scope.where.not(id: overrides.select(:repository_id)).where(installation_id: active)
        membership.or(fallback)
      end

      def chats(user)
        user.accessible_chat_sessions.active.where(chat_participants: { hidden_at: nil })
      end

      def proposal_chats(user)
        chats(user).where(id: ChatProposal.select(:chat_session_id))
      end

      def discover(context)
        user = context.user
        rows = { "docs" => true }
        rows["jobs"] = true if Job.visible_to(user).exists?
        rows["chats"] = true if chats(user).exists?
        available = proposal_chats(user)
        if available.exists?
          rows["proposals"] = true
          rows["currentProposals"] = true if available.exists?(id: route_id(context, "chats"))
        end
        repos = repositories(user)
        if repos.exists?
          rows["code"] = true
          rows["currentCode"] = true if repos.exists?(id: route_id(context, "repositories"))
        end
        rows
      end

      def route_id(context, collection)
        context.route[%r{\A(?:/app-shell)?/#{collection}/([1-9]\d{0,18})(?:/|\z)}, 1]
      end

      def lookup(key, query, context)
        return [] if context.cancelled?

        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.strip.downcase, "!")}%"
        if %w[code currentCode].include?(key)
          scope = repositories(context.user)
          scope = scope.where(id: route_id(context, "repositories")) if key == "currentCode"
          table = Repository.arel_table
          name = table[:owner].concat(Arel::Nodes.build_quoted("/")).concat(table[:name])
          scope.where(Arel::Nodes::NamedFunction.new("LOWER", [ name ]).matches(pattern, "!")).order(:owner, :name, :id).limit(context.limit).map do |repo|
            { type: "repository", id: repo.id.to_s, revision: repo.slug, label: repo.slug }
          end
        elsif %w[proposals currentProposals].include?(key)
          scope = proposal_chats(context.user)
          scope = scope.where(id: route_id(context, "chats")) if key == "currentProposals"
          scope = scope.where("LOWER(chat_sessions.title) LIKE ? ESCAPE '!'", pattern) if query.present?
          scope.order(updated_at: :desc, id: :desc).limit(context.limit).map do |chat|
            { type: "chat", id: chat.id.to_s, revision: chat.created_at.iso8601(6),
              label: [ "CHAT-#{chat.id}", chat.title ].compact.join(" · ").truncate(256) }
          end
        else
          []
        end
      end
    end
  end
end
