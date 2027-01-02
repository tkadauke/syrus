module Actions
  module Providers
    class Repositories
      KEY = "repositories"

      def self.revision(repo, preview_id = repo.preview_environments.active.maximum(:id))
        [ repo.updated_at.utc.iso8601(6), preview_id || 0 ].join("|")
      end

      def self.discover(context)
        actions = { "add" => true, (context.user.landing_paused? ? "resumeQueue" : "pauseQueue") => true }
        scopes(context).each do |keys, relation|
          break if context.cancelled?
          next unless relation.exists?

          keys.each { |key| actions[key] = true }
        end
        if context.current&.dig(:type) == "repository"
          if actions["stopPreview"]
            actions["startPreview"] = I18n.t("api.repository_preview.already_active")
            if PreviewEnvironment.where(repository_id: context.current[:id], state: "stopping").exists?
              actions["stopPreview"] = I18n.t("api.preview.stopping")
            end
          end
          if actions["probe"] && RepositoryExecutionProbe.in_flight.exists?(repository_id: context.current[:id])
            actions["probe"] = I18n.t("api.repositories.probe_in_flight")
          end
        end
        actions
      end

      def self.lookup(key, query, context)
        relation = scopes(context).find { |keys, _| keys.include?(key) }&.last
        return [] unless relation && !context.cancelled?

        if query.match?(/\A#\d+\z/)
          relation = relation.where(id: query.delete_prefix("#"))
        else
          owner, name = query.downcase.split("/", 2)
          match = ->(term) { "%#{Repository.sanitize_sql_like(term.to_s)}%" }
          relation = if name
            relation.where("LOWER(owner) LIKE ? AND LOWER(name) LIKE ?", match.call(owner), match.call(name))
          else
            relation.where("LOWER(owner) LIKE :q OR LOWER(name) LIKE :q", q: match.call(owner))
          end
        end
        repos = relation.order(:owner, :name).limit(context.limit).to_a
        previews = PreviewEnvironment.active.where(repository_id: repos.map(&:id)).group(:repository_id).maximum(:id)
        repos.map do |repo|
          { type: "repository", id: repo.id.to_s, revision: revision(repo, previews[repo.id]), label: repo.slug }
        end
      end

      def self.scopes(context)
        user = context.user
        read = Repository.accessible_to(user)
        if context.current&.dig(:type) == "repository"
          repo = read.find_by(id: context.current[:id])
          return [] unless repo && revision(repo) == context.current[:revision]

          read = read.where(id: repo.id)
        end
        write = read.where(id: Repository.writable_by(user).select(:id))
        access = read.where(id: RepositoryPolicy::Scope.new(user, Repository).resolve.select(:id))
        admin = user.admin? ? read : access
        preview = PreviewEnvironment.active.select(:repository_id).where.not(repository_id: nil)
        final = access.where(review_policy: "final_say")
        latest_probes = RepositoryExecutionProbe.group(:repository_id).select("MAX(id)")
        blocked = RepositoryExecutionProbe.where(id: latest_probes, status: "blocked", warning_override: false)
        documents = Document.where(attachable_type: "Repository")
        editable_members = RepositoryMembership.where.not(role: "admin").or(
          RepositoryMembership.where(repository_id: RepositoryMembership.where(role: "admin")
            .group(:repository_id).having("COUNT(*) > 1").select(:repository_id))
        )
        rules = [
          [ %w[copyLink preferences probe], read ],
          [ %w[chat], read.active ],
          [ %w[edit], admin ],
          [ %w[archive], admin.active ],
          [ %w[restore], admin.archived ],
          [ %w[override], read.where(id: blocked.select(:repository_id)) ],
          [ %w[job epic], write.active ],
          [ %w[skill deploy move], write.active.git ],
          [ %w[document], write ],
          [ %w[deleteDocument], write.where(id: documents.select(:attachable_id)) ],
          [ %w[download], read.where(id: documents.joins(:file_attachment).select(:attachable_id)) ],
          [ %w[startPreview], write.active.where.not(id: preview) ],
          [ %w[stopPreview], write.where(id: preview) ],
          [ %w[logs], read.where(id: PreviewEnvironment.select(:repository_id)) ],
          [ %w[addMember grant], access ],
          [ %w[role removeMember], access.where(id: editable_members.select(:repository_id)) ],
          [ %w[editGrant revoke], access.where(id: TeamRepository.select(:repository_id)) ],
          [ %w[addApprover], final ],
          [ %w[removeApprover], final.where(id: RepositoryFinalApprover.select(:repository_id)) ]
        ]
        if user.admin? || user.developer?
          rules << [ %w[release], admin.where(id: Job.visible_to(user).needs_triage.select(:repository_id)) ]
        end
        rules
      end
    end
  end
end
