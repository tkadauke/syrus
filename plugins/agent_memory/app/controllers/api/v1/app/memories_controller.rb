module Api
  module V1
    module App
      class MemoriesController < Syrus::Host::AppController
        include Syrus::Host::Paginatable

        PER_PAGE = 20
        AUDIT_EVENTS_PER_PAGE = 50

        around_action :guard_action_target, only: %i[update destroy publish unpublish], if: -> { params.key?(:action_revision) }

        def index
          render json: memories_payload
        end

        def metadata
          render json: memories_metadata
        end

        def create
          attrs = create_memory_params.to_h.symbolize_keys
          memory = AgentMemory::Entry.new(attrs)
          memory.user = Syrus::Host::Current.user
          return unless ensure_repository_scope_belongs_to_owner(memory, attrs)

          if memory.save
            render json: { message: "Memory created.", memory: memory_json(memory, changed: false) }, status: :created
          else
            render_validation_error(memory)
          end
        end

        def update
          memory = find_memory_for_owner_or_admin
          return unless memory

          attrs = update_memory_params.to_h.symbolize_keys

          if attrs[:scope] == "global"
            attrs.merge!(scope_id: nil, published: false)
          elsif attrs[:scope_id].present?
            return unless ensure_repository_scope_belongs_to_owner(memory, attrs)
          end

          if memory.update(attrs)
            render json: { message: "Memory updated.", memory: memory_json(memory, changed: true) }
          else
            render_validation_error(memory)
          end
        end

        def destroy
          memory = find_memory_for_owner_or_admin
          return unless memory

          memory.soft_delete_by!(Syrus::Host::Current.user)
          render json: { message: "Memory deleted." }
        end

        def publish
          memory = find_memory_for_owner_or_admin
          return unless memory

          if !memory.repository?
            render_error("validation_failed", "Only repository-scoped memories can be published.",
                         status: :unprocessable_content)
          elsif !repository_scope_belongs_to_owner?(memory)
            render_error("validation_failed", "Repository must belong to the memory owner.",
                         status: :unprocessable_content)
          elsif memory.update(published: true)
            render json: { message: "Memory published.", memory: memory_json(memory, changed: true) }
          else
            render_validation_error(memory)
          end
        end

        def unpublish
          memory = find_memory_for_owner_or_admin
          return unless memory

          if memory.update(published: false)
            render json: { message: "Memory unpublished.", memory: memory_json(memory, changed: true) }
          else
            render_validation_error(memory)
          end
        end

        def audit_events
          memory = find_memory_for_owner_or_admin
          return unless memory

          events = memory.audit_events.includes(:actor_user).reorder(id: :desc)
          events = events.where("agent_memory_audit_events.id < ?", params[:before]) if params[:before].present?
          events = events.limit(AUDIT_EVENTS_PER_PAGE + 1).to_a
          has_more = events.length > AUDIT_EVENTS_PER_PAGE
          events = events.first(AUDIT_EVENTS_PER_PAGE)

          render json: {
            memory_id: memory.id,
            audit_events: events.reverse.map { |event| audit_event_json(event) },
            next_cursor: has_more ? events.last.id : nil
          }
        end

        private

        def memories_payload
          relation = filtered_memories
          total = relation.count
          page = page_param
          per_page = per_page_param
          total_pages = (total.to_f / per_page).ceil
          memories = relation
            .includes(:user, :repository, :deleted_by_user)
            .order(created_at: :desc, id: :desc)
            .offset((page - 1) * per_page)
            .limit(per_page)

          {
            memories: memories.map { |memory| memory_json(memory, changed: memory.updated_at != memory.created_at) },
            filter: memory_filter.to_h,
            deleted: deleted_filter?,
            current_user: {
              id: Syrus::Host::Current.user.id,
              admin: Syrus::Host::Current.user.admin?
            },
            pagination: {
              page: page,
              per_page: per_page,
              total: total,
              total_pages: total_pages
            }
          }
        end

        def memories_metadata
          {
            provider: Syrus::Host::Memory.provider,
            kinds: ::AgentMemory::Entry::KIND,
            scopes: ::AgentMemory::Entry::TOOL_SCOPES,
            repositories: Syrus::Host::Current.user.repositories.active.order(:owner, :name).map { |repository| repository_json(repository) },
            controls: { filter_schema: Syrus::Host::Filters::Schema.for(subject: :memory, user: Syrus::Host::Current.user) }
          }
        end

        def filtered_memories
          scope = memory_filter.apply(visible_memories)
          params[:compose].to_s.match?(/\A[1-9]\d*\z/) ? scope.where(id: params[:compose]) : scope
        end

        def memory_filter
          @memory_filter ||= ::AgentMemory::Filter.from_params(params, user: Syrus::Host::Current.user)
        end

        def visible_memories
          base = Syrus::Host::Current.user.admin? ? ::AgentMemory::Entry.all : ::AgentMemory::Entry.where(user_id: Syrus::Host::Current.user.id)
          deleted_filter? ? base.deleted : base.active
        end

        def deleted_filter?
          ActiveModel::Type::Boolean.new.cast(params[:deleted]) || false
        end

        def guard_action_target
          key = { "destroy" => "delete", "update" => "edit" }.fetch(action_name, action_name)
          provider = ::AgentMemory::ActionProvider
          target = { type: "memory", id: params[:id], revision: params[:action_revision] }
          Syrus::Host::Actions.with_targets!(
            provider:, command: "agent_memory.memories.#{key}", account: params[:action_account].to_i,
            targets: [ target ], type: "memory", scope: ->(user) { provider.records(user, key) },
            eligible: ->(user, _) { provider.selected?(user) },
            revision: ->(record) { provider.identity(record)[:revision] }
          ) { yield }
        rescue Syrus::Host::Actions::Stale
          head :conflict unless performed?
        end

        def find_memory_for_owner_or_admin
          memory = ::AgentMemory::Entry.find(params[:id])
          return memory if Syrus::Host::Current.user.admin? || memory.user_id == Syrus::Host::Current.user.id

          render_error("forbidden", "You do not have permission to access this memory.", status: :forbidden)
          nil
        end

        def memory_json(memory, changed: false)
          can_manage = Syrus::Host::Current.user.admin? || memory.user_id == Syrus::Host::Current.user.id
          can_publish = can_manage && memory.repository? && repository_scope_belongs_to_owner?(memory)

          {
            id: memory.id,
            kind: memory.kind,
            scope: memory.scope,
            scope_id: memory.scope_id,
            repository_name: memory.repository? ? memory.repository&.slug : nil,
            content: memory.content,
            published: memory.published?,
            changed: changed,
            deleted_at: memory.deleted_at&.iso8601,
            deleted_by: memory.deleted_by_user && {
              id: memory.deleted_by_user_id,
              name: memory.deleted_by_user.display_name
            },
            created_at: memory.created_at.iso8601,
            updated_at: memory.updated_at.iso8601(6),
            owner: {
              id: memory.user_id,
              name: memory.user.display_name
            },
            permissions: {
              can_manage: can_manage,
              can_publish: can_publish
            }
          }
        end

        def audit_event_json(event)
          {
            id: event.id,
            event_type: event.event_type,
            actor: audit_actor_json(event),
            previous: {
              content: event.previous_content,
              kind: event.previous_kind,
              confidence: event.previous_confidence
            },
            new: {
              content: event.new_content,
              kind: event.new_kind,
              confidence: event.new_confidence
            },
            created_at: event.created_at.iso8601
          }
        end

        def audit_actor_json(event)
          case event.actor_kind
          when "user"
            { kind: "user", id: event.actor_user_id, name: event.actor_user&.display_name }
          when "agent"
            { kind: "agent", run_id: event.actor_run_id }
          else
            { kind: "system" }
          end
        end

        def repository_json(repository)
          {
            id: repository.id,
            name: repository.slug
          }
        end

        def ensure_repository_scope_belongs_to_owner(memory, attrs)
          return true if repository_scope_belongs_to_owner?(memory, attrs)

          render_error("validation_failed", "Repository must belong to the memory owner.",
                       status: :unprocessable_content)
          false
        end

        def repository_scope_belongs_to_owner?(memory, attrs = nil)
          attrs ||= {}
          scope = attrs.key?(:scope) ? attrs[:scope] : memory.scope
          scope_id = attrs.key?(:scope_id) ? attrs[:scope_id] : memory.scope_id
          return true unless scope == "repository" && scope_id.present?

          if memory.repository && memory.scope_id.to_s == scope_id.to_s
            return memory.repository.user_id == memory.user_id
          end

          Syrus::Host::RepositoryRecord.exists?(id: scope_id, user_id: memory.user_id)
        end

        def create_memory_params
          normalized_memory_params.permit(:content, :kind, :scope, :scope_id)
        end

        def update_memory_params
          normalized_memory_params.permit(:content, :kind, :scope, :scope_id)
        end

        def normalized_memory_params
          source = params[:memory].presence || params
          permitted = source.permit(:content, :kind, :scope, :scope_id, :repository_id)
          if permitted[:scope] == "repository" && permitted[:scope_id].blank? && permitted[:repository_id].present?
            permitted[:scope_id] = permitted[:repository_id]
          end
          permitted.except(:repository_id)
        end

        def render_validation_error(memory)
          render_error("validation_failed", memory.errors.full_messages.to_sentence,
                       status: :unprocessable_content)
        end
      end
    end
  end
end
