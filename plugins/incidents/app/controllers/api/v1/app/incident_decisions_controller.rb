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

        def index
          incident = ::Incidents::Policy.new(@human).find!(params[:incident_id]) if params[:incident_id].present?
          page = ::Incidents::DecisionPage.new(@human, incident: incident, before: params[:before], history: params[:history] == "1")
          rows = page.rows.map { |row| serialize(row, eligible: page.eligible?(row)) }
          render json: { decisions: rows, state: incident&.decision_state, next_before: page.next_before }
        end

        def create
          attrs = params.expect(proposal: {}).to_h
          incident = ::Incidents::Policy.new(@human).find!(params[:incident_id]) if params[:incident_id].present?
          row = ::Incidents::Decisions.propose!(action: params.require(:operation), proposal: attrs,
            incident_id: incident&.id, rationale: params.require(:rationale), evidence: params.require(:evidence),
            idempotency_key: params.require(:idempotency_key))
          render json: { decision: serialize(row) }
        end

        def decide
          event = ::Incidents::Decisions.decide!(id: params[:id], revision: params.require(:revision),
            outcome: params.require(:outcome), reason: params[:reason])
          render json: { event: event.attribution }
        end

        private

        def require_human
          response.headers["Cache-Control"] = "private, no-store"
          @human = ::Incidents::Decisions.human!
        end

        def serialize(row, eligible: row.policy.eligible?(@human))
          data = row.slice(:id, :action, :revision, :rationale, :evidence)
          preview = row.audience_preview || {}
          data[:proposal] = row.proposal.except("repository_ids", "repository_id").merge(preview.except("repositories"))
          data[:repositories] = preview["repositories"]
          data[:requester] = row.requester.attribution
          data[:decision] = row.decision&.attribution
          data[:can_decide] = !row.decision && eligible
          data[:can_withdraw] = !row.decision && row.requester.actor_kind == "human" && row.requester.user_id == @human.id
          data
        end
      end
    end
  end
end
