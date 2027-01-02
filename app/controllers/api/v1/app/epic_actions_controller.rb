module Api
  module V1
    module App
      class EpicActionsController < EpicsController
        Provider = ::Actions::Providers::Epics
        Stale = Syrus::Host::Actions::Stale

        before_action :require_action_session
        rescue_from Stale, UnavailableTransition, Epic::NotStartable, AASM::InvalidTransition do
          render_error("stale_epic", I18n.t("api.epics.action_stale"), status: :conflict)
        end
        rescue_from ActiveRecord::RecordInvalid, Unlanding::Create::Ineligible, Unlanding::Eligibility::Disabled do |error|
          render_error("validation_failed", error.message, status: :unprocessable_content)
        end

        def preview
          if @key == "new"
            raise Stale unless @targets.empty? && Repository.writable_by(Current.user).active.exists?
            return render json: {}
          end

          raise Stale unless @targets.one?
          target = ::Actions::Catalog.identity(@targets.first)
          raise Stale unless target && target[:type] == "epic"

          epic = policy_scope(Epic).find(target[:id])
          raise Stale unless target[:id] == epic.id.to_s && Provider.revision(epic) == target[:revision]
          raise Stale unless @policy.status(@key, epic) == true

          details = { slug: epic.slug, title: epic.title, repository_id: epic.repository_id, path: epic_path(epic) }
          extras = {
            "state" => -> { { states: @policy.transitions(epic) } },
            "remove_dependency" => -> { { dependencies: removable_options(epic) } },
            "approval" => -> { { mode: epic.auto_approve_mode, modes: AutoApproveModes::MODES } },
            "plan" => -> { reversal(epic) },
            "unland" => -> { reversal(epic) },
            "restack" => -> { reviewed(EpicRestackPlan.for(epic)) }
          }
          render json: details.merge(extras.fetch(@key, -> { {} }).call)
        end

        def execute
          operation = {
            "archive" => ->(epic) { epic.archive! },
            "claim" => ->(epic) { epic.claim!(Current.user); epic.claim_unowned_child_jobs!(Current.user) },
            "unclaim" => ->(epic) { epic.unclaim!(claimant: Current.user, force: Current.user.admin? || epic.owner_id.blank?) },
            "reassign" => method(:assign_owner),
            "start" => method(:start_one),
            "bulk_start" => method(:start_one),
            "state" => method(:change_state),
            "backlog" => ->(epic) { epic.move_to_backlog! },
            "add_dependency" => method(:attach_dependency),
            "remove_dependency" => method(:detach_dependency),
            "approval" => ->(epic) { epic.update!(auto_approve_mode: params.require(:value)) },
            "restack" => method(:restack),
            "unland" => method(:reverse_landing)
          }.fetch(@key) { raise Stale }
          check = @key == "bulk_start" ? "start" : @key
          records = Syrus::Host::Actions.with_targets!(
            provider: Provider, command: "core.epics.#{@key}", account: params[:account],
            targets: @targets, type: "epic", scope: Provider.method(:scope),
            eligible: ->(user, epic) { Provider.new(user).status(check, epic) == true },
            revision: Provider.method(:revision)
          ) do |_user, epics|
            epics.each do |epic|
              operation.call(epic)
              # Edge changes and repair workflows also consume the reviewed revision.
              epic.touch unless epic.saved_change_to_updated_at?
            end
          end
          if check == "start" || (@key == "state" && params[:value] == "in_progress")
            records.each { |epic| epic.reload.start_released_child_workflows_if_ready! }
          end
          render json: { message: @notice || I18n.t("api.epics.updated"), ids: records.map(&:id) }
        end

        private

        def require_action_session
          response.headers["Cache-Control"] = "private, no-store"
          return head :forbidden if current_invocation_context
          raise Stale unless Current.user.id == params[:account]

          @key = params.require(:command)
          # Strong parameters can drop malformed array entries. Reject the
          # original selection as a whole before any target can be lost.
          @targets = request.request_parameters["targets"]
          raise Stale unless @targets.is_a?(Array) && @targets.all? { |row| ::Actions::Catalog.identity(row) }
          raise Stale unless @key.is_a?(String)
          raise Stale unless @key == "bulk_start" || @targets.size == (@key == "new" ? 0 : 1)

          @policy = Provider.new(Current.user)
        end

        def start_one(epic)
          epic.start_implementing!(actor: Current.user)
          auto_claim_started_epic!(epic, "in_progress")
        end

        def change_state(epic)
          state = params.require(:value)
          raise Stale unless @policy.transitions(epic).include?(state)

          transition_epic_state!(epic, state, override: false)
        end

        def assign_owner(epic)
          owner = User.find_by(email_address: params.require(:value).to_s.strip.downcase)
          raise Stale unless owner && owner.id != epic.owner_user_id && RepositoryPolicy.new(owner, epic.repository).write?

          epic.reassign!(owner, actor: Current.user)
          epic.reassign_child_jobs_to_owner!(owner)
        end

        def attach_dependency(epic)
          number = params.require(:value).to_s[/\A(?:epic-)?([0-9]+)\z/i, 1]
          raise Stale unless number

          other = policy_scope(Epic).lock.find_by!(number:)
          raise Stale unless RepositoryPolicy.new(Current.user, other.repository).write? && !other.archived?

          epic.dependencies.create!(depends_on_epic: other, derived: false)
        end

        def removable_options(epic)
          @policy.removable.where(epic_id: epic.id).includes(:depends_on_epic).map do |edge|
            { id: edge.id, label: "#{edge.depends_on_epic.slug} · #{edge.depends_on_epic.title}" }
          end
        end

        def detach_dependency(epic)
          edge_id = params.require(:value).to_s
          raise Stale unless edge_id.match?(/\A[1-9][0-9]*\z/)

          @policy.removable.where(epic_id: epic.id).lock.find(edge_id).destroy!
        end

        def reviewed(plan)
          { plan:, review: Digest::SHA256.hexdigest(plan.to_json) }
        end

        def reversal(epic)
          reviewed(Unlanding::Create.plan!(original: epic, user: Current.user).to_h)
        end

        def reverse_landing(epic)
          rollback = Unlanding::Create.call!(original: epic, user: Current.user) do |plan|
            raise Stale unless reviewed(plan.to_h)[:review] == params.require(:review)
          end
          @notice = I18n.t("api.job_metadata.unland_started", rollback: rollback.slug)
        end

        def restack(epic)
          plan = EpicRestackPlan.for(epic)
          raise Stale unless plan.fetch("actions").any? && reviewed(plan)[:review] == params.require(:review)
          order = plan.fetch("branch_order").pluck("job_id")
          plan.fetch("branch_order").each_with_index do |node, index|
            parent = node["target_parent_job_id"]
            raise Stale if parent && order.include?(parent) && order.index(parent) >= index
          end

          action = ChatPendingAction.create!(
            action: "restack_epic", user: Current.user, repository: epic.repository,
            reason: params.require(:value).to_s.strip, requested_by: "operator",
            payload: { "epic_id" => epic.id, "strategy" => "dependency_topology", "plan" => plan, "require_matching_plan" => true }
          )
          raise Stale unless action.confirm!(user: Current.user)
        rescue ArgumentError
          raise Stale
        end
      end
    end
  end
end
