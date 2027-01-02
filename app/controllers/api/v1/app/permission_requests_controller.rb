module Api
  module V1
    module App
      class PermissionRequestsController < BaseController
        rescue_from Syrus::Host::Actions::Stale do
          render_error("stale_permission_decision", I18n.t("api.permission_requests.smart_decision.stale"), status: :conflict)
        end

        PER_PAGE = 50

        def index
          page = [ params[:page].to_i, 1 ].max
          summary_view = params[:view] == "summary"
          requested_limit = params[:limit].presence&.to_i || 5
          per_page = summary_view ? [[requested_limit, 1].max, 5].min : PER_PAGE
          filter = Permissions::RequestFilter.new(scope, ::Filters::QueryParam.decode(params[:q]))
          relation = filter.apply.order(created_at: :desc, id: :desc)
          pending = pending_requests(relation)
          groups = grouping.group(pending)
          history = summary_view ? relation.none : relation.where.not(state: "pending")
          total = groups.size + history.count
          summary = request_summary(pending, groups)
          offset = (page - 1) * per_page
          rows = groups.drop(offset).take(per_page)
          history_rows = history.offset([ offset - groups.size, 0 ].max).limit(per_page - rows.size)
            .preload(:origin, :subject, :repository, authorization_items: [ :prerequisites, :resulting_authority ])
          fresh_when(etag: [ "permission-requests", Current.user.id, I18n.locale, params[:q], summary_view, page, per_page, total, summary,
            relation.maximum(:updated_at)&.iso8601(6),
            PendingActionItem.where(chat_pending_action_id: relation.select(:id)).maximum(:updated_at)&.iso8601(6) ], public: false)
          return if performed?
          payload = {
            requests: rows.map { |members| present_group(members, summary_view) } + history_rows.map { |request| present(request) },
            summary:,
            pagination: { page:, per_page:, total:, total_pages: (total.to_f / per_page).ceil }
          }
          payload[:filter_options] = filter.options unless summary_view
          render json: payload
        end

        def count
          summary = request_summary(pending_requests(scope))
          fresh_when(etag: [ "permission-request-count", Current.user.id, summary, scope.maximum(:updated_at)&.to_i ], public: false)
          render json: { summary: } unless performed?
        end

        def show
          request = scope.preload(:origin, :subject, :repository,
            authorization_items: [ :prerequisites, :resulting_authority ]).find(params[:id])
          render json: { request: present(request) }
        end

        def decide
          command = params[:decision] == "approved" ? "approveOnce" : "deny"
          requests = with_action_request(command) { decide_requests!([ params[:id] ]) }
          render json: { request: slim_request(requests.first.reload) }
        rescue Permissions::RequestResource::Changed => error
          render_error("stale_permission_decision", error.message, status: :conflict)
        rescue ArgumentError, ActiveRecord::RecordInvalid => error
          render_error("invalid_permission_decision", error.message, status: :unprocessable_content)
        end

        def batch_decide
          ids = params.require(:request_ids)
          requests = if params.key?(:action_targets)
            targets = params.expect(action_targets: [ [ :type, :id, :revision ] ]).map(&:to_h)
            raise Syrus::Host::Actions::Stale if current_invocation_context || targets.pluck(:id) != ids.map(&:to_s)

            with_action_targets("review", targets) { decide_requests!(ids) }
          else
            decide_requests!(ids)
          end
          render json: { requests: requests.map { |request| slim_request(request.reload) } }
        rescue Permissions::RequestResource::Changed, Permissions::SmartDecision::AlreadyDecided => error
          render_error("stale_permission_decision", error.message, status: :conflict)
        rescue ArgumentError, ActiveRecord::RecordInvalid => error
          render_error("invalid_permission_decision", error.message, status: :unprocessable_content)
        end

        # Applies the adaptive rule/lease and authorizes the waiting invocation in
        # one transaction; a stale preview or ceiling creates neither.
        def smart_decide
          request = scope.find(params[:id])
          item = request.authorization_items.find(params[:item_id])
          result = Permissions::AuthorizationDecision.new(request:, item:, user: Current.user)
            .call(decision: "approved", smart: { duration: params.require(:duration).to_s, digest: params[:digest].to_s,
                                               prefix: params[:prefix].presence, breadth: params[:breadth].presence })
          render json: { request: slim_request(request.reload), additional_resolved: result.additional_resolved }
        rescue Permissions::RequestResource::Changed, Permissions::SmartDecision::AlreadyDecided, Permissions::RuleDraft::Stale => error
          render_error("stale_permission_decision", error.message, status: :conflict)
        rescue ArgumentError, ActiveRecord::RecordInvalid => error
          render_error("invalid_permission_decision", error.message, status: :unprocessable_content)
        end

        def dismiss
          request = with_action_request("dismiss") do
            record = scope.find(params[:id])
            record if record.dismiss!
          end
          if request
            render json: { request: slim_request(request.reload) }
          else
            render_error("permission_request_not_dismissible", I18n.t("api.permission_requests.not_dismissible"), status: :unprocessable_content)
          end
        end

        private

        def with_action_request(command, &operation)
          return yield unless params.key?(:action_revision)

          raise Syrus::Host::Actions::Stale if current_invocation_context || (command == "approveOnce" && params[:duration] != "invocation")

          targets = [ { type: "permission_request", id: params[:id].to_s, revision: params[:action_revision] } ]
          with_action_targets(command, targets, &operation)
        end

        def with_action_targets(command, targets, &operation)
          Syrus::Host::Actions.with_targets!(
            provider: ::Actions::Providers::Access, command: "core.access.#{command}", account: params[:action_account].to_i, targets:,
            type: "permission_request", scope: ->(_user) { scope },
            eligible: ->(_user, row) { row.pending? && row.actionable? },
            revision: ->(row) { row.updated_at.iso8601(6) }
          ) { operation.call }
        end

        def scope
          ChatPendingAction.where(user: Current.user, request_kind: "authorization_request")
        end

        def decide_requests!(ids)
          ids = Array(ids).map(&:to_i).uniq
          raise ArgumentError, "at least one request is required" if ids.empty?
          decision = params.require(:decision).to_s
          raise ArgumentError, "decision must be approved or denied" unless decision.in?(%w[approved denied])

          permission_requests = scope.where(id: ids, action: Permissions::PermissionRequest::ACTION).order(:id).to_a
          return decide_coworker_permission_requests!(ids, permission_requests, decision) if permission_requests.any?

          requests = []
          ChatPendingAction.transaction do
            requests = scope.where(id: ids).order(:id).lock.to_a
            raise ActiveRecord::RecordNotFound if requests.length != ids.length
            items = PendingActionItem.where(chat_pending_action_id: ids).order(:id).lock.to_a
            if params.key?(:snapshot)
              ActiveRecord::Associations::Preloader.new(records: requests, associations: [ :origin, :subject, :user ]).call
              ActiveRecord::Associations::Preloader.new(records: items, associations: :prerequisites).call
              by_request = items.group_by(&:chat_pending_action_id)
              requests.each { |request| request.association(:authorization_items).target = by_request.fetch(request.id, []) }
            end
            if ids.many? && requests.any? { |request| request.payload["tool_name"].present? } && !params.key?(:snapshot)
              raise ArgumentError, I18n.t("api.permission_requests.smart_decision.stale")
            end
            if params.key?(:snapshot)
              unless grouping.reviewed?(requests, params[:snapshot]) && (params[:duration].blank? || params[:duration] == "invocation")
                raise Permissions::SmartDecision::AlreadyDecided, I18n.t("api.permission_requests.smart_decision.stale")
              end
            end
            validate_decision!(requests, items, decision)
            duration = decision == "approved" ? selected_duration(items) : nil
            executable, record_only = requests.partition { |request| request.payload.to_h["tool_name"].present? }
            record_only.flat_map(&:authorization_items).each do |item|
              changed = item.decide!(decision, principal: Current.user, duration:, reason: params[:reason])
              raise ArgumentError, "request is no longer actionable" unless changed
            end
            record_only.each { |request| request.update!(state: decision == "approved" ? "confirmed" : "rejected") }
            executable.each do |request|
              request.authorization_items.select(&:actionable?).each do |item|
                Permissions::AuthorizationDecision.new(request:, item:, user: Current.user).call(decision:)
              end
            end
          end
          requests
        end

        # A coworker permission request carries no invocation: it can only be
        # denied here, or approved through the adaptive rule so the owner always
        # sees the exact authority being created.
        def decide_coworker_permission_requests!(ids, permission_requests, decision)
          raise ArgumentError, "coworker permission requests cannot be decided together with other requests" if permission_requests.length != ids.length
          raise ArgumentError, I18n.t("api.permission_requests.smart_decision.duration_required") unless decision == "denied"

          ChatPendingAction.transaction do
            locked = scope.where(id: ids).order(:id).lock.to_a
            raise ActiveRecord::RecordNotFound if locked.length != ids.length
            items = locked.map { |request| request.authorization_items.lock.to_a }
            unless locked.all? { |request| request.pending? && request.actionable? } && items.all? { |list| list.one? && list.first.actionable? }
              raise ArgumentError, "request is no longer actionable"
            end

            locked.zip(items).each do |request, list|
              Permissions::AuthorizationDecision.new(request:, item: list.first, user: Current.user).call(decision: "denied")
            end
            permission_requests = locked
          end
          permission_requests
        end

        def validate_decision!(requests, items, decision)
          raise ArgumentError, "request is no longer actionable" unless requests.all? { |request| request.pending? && request.actionable? }
          raise ArgumentError, "all request items must be pending" if items.empty? || items.any? { |item| !item.pending? }
          selected_duration(items) if decision == "approved"
        end

        def selected_duration(items)
          duration = params[:duration].presence || "invocation"
          raise ArgumentError, "duration is not compatible with every request item" unless items.all? { |item| item.requested_durations.include?(duration) }

          duration
        end

        def present(request, summary: false)
          Permissions::RequestPresenter.new(request, current_user: Current.user, summary:, descriptors: grouping.descriptors).as_json
        end

        def slim_request(request)
          { id: request.id, state: request.state, checkpoint_state: request.checkpoint_state }
        end

        def grouping = @grouping ||= Permissions::RequestGroups.new

        def pending_requests(relation)
          relation.where(state: "pending").preload(:user, :origin, :subject, :repository,
            authorization_items: [ :prerequisites, :resulting_authority ]).to_a
        end

        def present_group(members, summary)
          return present(members.first, summary:) if members.one?

          cards = members.map do |member|
            card = present(member, summary: true)
            card[:items].first[:arguments] = ToolPayloadRedactor.redact(member.authorization_items.first.normalized_arguments)
            card
          end
          cards.first.merge(group: { members: cards, snapshot: grouping.snapshot(members),
            origin_count: members.map { |member| [ member.origin_type, member.origin_id ] }.uniq.size })
        end

        def request_summary(pending, groups = grouping.group(pending))
          blocked = pending.filter_map do |request|
            next unless request.checkpoint_state == "waiting" && Permissions::RequestLifetime.active?(request)

            [ request.origin_type, request.origin_id, request.subject_type, request.subject_id ]
          end
          {
            pending_count: groups.size, raw_pending_count: pending.size,
            blocked_agent_count: blocked.uniq.size
          }
        end
      end
    end
  end
end
