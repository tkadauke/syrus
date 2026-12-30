module Api
  module V1
    module App
      class IncidentDecisionsController < Syrus::Host::AppController
        before_action :require_human

        rescue_from ::Incidents::Decisions::Forbidden do
          render_error("forbidden", I18n.t("incidents.forbidden"), status: :forbidden)
        end
        rescue_from ::Incidents::Decisions::Conflict do
          render_error("decision_conflict", I18n.t("incidents.conflict"), status: :conflict)
        end
        rescue_from ::Incidents::Decisions::Invalid, ActiveRecord::RecordInvalid do
          render_error("invalid_request", I18n.t("incidents.invalid"), status: :unprocessable_content)
        end

        def timeline
          entry = Integer(params[:entry_id], 10) if params[:entry_id]
          render json: ::Incidents::Timeline.new(params[:id]).page(
            before: params[:before], digest: params[:digest] == "1", entry_id: entry)
        rescue ArgumentError, TypeError
          raise ::Incidents::Decisions::Invalid
        end

        def publish
          args = params.permit(:operation, :body, :parent_id, :entry_id, :version, :occurred_at, :reason).to_h
          render json: ::Incidents::Timeline.new(params[:id]).publish!(**args.symbolize_keys)
        rescue ArgumentError
          raise ::Incidents::Decisions::Invalid
        end

        def respond
          team = ::Incidents::Participation.new(params[:id])
          args = params.permit(:operation, :rationale, :evidence, :revision, :idempotency_key, proposal: {}).to_h
          render json: team.response!(**args.symbolize_keys.with_defaults(proposal: {}))
        rescue ArgumentError
          raise ::Incidents::Decisions::Invalid
        end

        def participants
          team = ::Incidents::Participation.new(params[:id])
          render json: team.roster.merge(team.options)
        end

        def participate
          team = ::Incidents::Participation.new(params[:id])
          args = request.request_parameters.symbolize_keys.except(:operation, :incident_decision)
          operation = params.require(:operation)
          if operation == "preview"
            raise ::Incidents::Decisions::Invalid unless args.keys == [ :repository_id ]

            render json: team.preview(**args)
          else
            render json: team.change!(operation, **args)
          end
        end

        def index
          incident = ::Incidents::Policy.new(@human).find!(params[:incident_id]) if params[:incident_id].present?
          page = ::Incidents::DecisionPage.new(@human, incident: incident, before: params[:before], history: params[:history] == "1")
          rows = page.rows.map { |row| serialize(row, eligible: page.eligible?(row), decision: page.decision_for(row)) }
          render json: { decisions: rows, state: incident&.decision_state, next_before: page.next_before }
        end

        def options
          repos = ::Incidents::Policy.new(@human).repositories.where(id: Syrus::Host::RepositoryRecord.writable_by(@human).select(:id))
          members = ::Incidents::Filing.leads(repos.ids)
          render json: { user_id: @human.id, leads: members,
            repositories: repos.order(:owner, :name).map { |repo| { id: repo.id, slug: repo.slug } } }
        end

        def show
          row = ::Incidents::DecisionRequest.find_by!(action: %w[file expand_audience resolve reopen complete update mitigate reactivate activate], id: params[:id])
          raise ::Incidents::Decisions::Forbidden unless row.policy.visible?(@human)

          decision = serialize(row.filed_revision(@human))
          if (source = row.incident)
            decision[:source] = { display_id: source.display_id, title: ::Incidents::SharedText.redact(source.title), web_path: source.web_path }
          end
          render json: { decision: decision }
        end

        def preview
          render json: filing.preview
        end

        def preview_attachment
          render json: attachment.preview
        end

        def attach
          event = attachment.attach!(revision: params.require(:revision), key: params.require(:idempotency_key))
          render json: { event: event.attribution }
        end

        def file
          event = filing.file!(revision: params.require(:revision), key: params.require(:idempotency_key),
            replaces_id: params[:replaces_id], replaces_revision: params[:replaces_revision])
          render json: { event: event.attribution }
        end

        def create
          attrs = params.expect(proposal: {}).to_h
          incident = ::Incidents::Policy.new(@human).find!(params[:incident_id]) if params[:incident_id].present?
          row = ::Incidents::Decisions.propose!(action: params.require(:operation), proposal: attrs,
            incident_id: incident&.id, rationale: params.require(:rationale), evidence: params.require(:evidence),
            idempotency_key: params.require(:idempotency_key), preview_revision: params[:preview_revision])
          render json: { decision: serialize(row) }
        end

        def decide
          event = ::Incidents::Decisions.decide!(id: params[:id], revision: params.require(:revision),
            outcome: params.require(:outcome), reason: params[:reason])
          render json: { event: event.attribution }
        end

        private

        def attachment
          ::Incidents::EvidenceAttachment.new(reference: params.require(:incident_id), evidence: params.require(:evidence),
            replaces_id: params[:replaces_id], replaces_revision: params[:replaces_revision])
        end

        def filing
          ::Incidents::Filing.new(proposal: params.expect(proposal: {}).to_h,
            rationale: params.require(:rationale), evidence: params.require(:evidence))
        end

        def require_human
          response.headers["Cache-Control"] = "private, no-store"
          @human = ::Incidents::Decisions.human!
        end

        def serialize(row, eligible: row.policy.eligible?(@human), decision: row.decision)
          data = ::Incidents::SharedText.fields(row.slice(:id, :action, :revision, :rationale, :evidence))
          preview = row.audience_preview || {}
          data[:proposal] = ::Incidents::SharedText.fields(row.proposal.except("repository_ids", "repository_id"))
            .merge(preview.except("repositories"))
          data[:repository_ids] = row.proposal["repository_ids"] if row.action == "file"
          data[:repositories] = preview["repositories"]
          data[:requester] = row.requester.attribution
          data[:decision] = decision&.attribution
          data[:can_decide] = !decision && eligible
          data[:can_withdraw] = !decision && row.requester.actor_kind == "human" && row.requester.user_id == @human.id
          data
        end
      end
    end
  end
end
