module Api
  module V1
    module App
      class IncidentsController < Syrus::Host::AppController
        PER_PAGE = 50

        before_action :require_incidents

        def index
          return report(policy.scope) if params[:report] == "1"

          if params[:overdue] == "1"
            user = Syrus::Host::Current.user
            overdue = ::Incidents::Work.overdue_by_incident(user, policy, Time.current.in_time_zone(user.time_zone).to_date)
            rows = overdue.map { |record, ids| summary(record).merge(overdue: ids.size, web_path: "#{record.web_path}?work=1#timeline") }
            return render json: { incidents: rows, next_before: nil }
          end

          return render_index(policy.scope) if params[:q].present?

          updates = ::Incidents::SubscriptionUpdates.new(Syrus::Host::Current.user, policy).recent unless params[:before].present?
          render_index(policy.scope, updates: updates)
        end

        def repository_index
          scope = policy.for_repository(params[:repository_id])
          return report(scope) if params[:report] == "1"

          render_index(scope)
        end

        def show
          incident = policy.find!(params[:id])
          destination = policy.canonical_for(incident) if incident.merged_into_id
          if destination && params[:source] != "1"
            return render json: { redirect_to: destination.web_path }
          end

          human = Syrus::Host::Current.interactive_user
          responding = human && ::Incidents::Responder.exists?(incident: incident, user_id: human.id)
          sources = policy.scope.where(merged_into_id: incident.id).order(:id)
          matches = if responding && !incident.planned? && !incident.merged_into_id
            ::Incidents::Filing.matches(human, policy.repositories_for(incident).ids, incident.title, excluding: incident.id)
          end
          repositories = policy.repositories_for(incident).order(:id).map { |repo| { id: repo.id, slug: repo.slug } }
          render json: { incident: summary(incident).merge(
            merged: incident.merged_into_id.present?, canonical: destination && summary(destination),
            sources: sources.map { |source| summary(source) }, matches: matches,
            response: ::Incidents::ResponseHistory.new(incident).payload.merge(
              responding: !!responding && !incident.merged_into_id),
            intake: ::Incidents::SharedText.fields(incident.intake), lead_user_id: incident.lead_user_id,
            impact: ::Incidents::SharedText.redact(incident.impact), objective: ::Incidents::SharedText.redact(incident.objective),
            repositories: repositories
          ) }
        end

        def preview
          incident = policy.find!(params[:id])
          render json: { incident: summary(policy.canonical_for(incident) || incident) }
        end

        private

        def require_incidents
          response.headers["Cache-Control"] = "private, no-store"
          return if ::Incidents.enabled?

          render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "incidents"), status: :not_found)
        end

        def policy
          @policy ||= ::Incidents::Policy.new(Syrus::Host::Current.user)
        end

        def report(scope)
          render json: ::Incidents::Report.new(Syrus::Host::Current.user, policy, params).call(scope.canonical)
        end

        def render_index(scope, updates: nil)
          user = Syrus::Host::Current.user
          tree = Syrus::Host::Filters::QueryParam.decode(params[:q])
          filter = ::Incidents::SearchFilter.new(tree, user: user)
          controls = { filter: filter.to_h, filter_schema: Syrus::Host::Filters::Schema.for(subject: :incident, user: user) }
          controls[:filter_schema].each do |chip|
            field = chip.fetch("field")
            chip["label"] = I18n.t("incidents.filters.#{field}") if %w[created_at updated_at].include?(field)
          end
          if filter.active?
            offset = params[:offset].to_s.to_i.clamp(0, 2**31 - 1)
            matches = filter.page(scope, offset, PER_PAGE + 1)
            summaries = list_summaries(matches.first(PER_PAGE).map(&:first))
            rows = matches.first(PER_PAGE).map do |record, match|
              summaries.fetch(record.id).merge(snippet: match[:snippet], web_path: match[:path] || record.web_path,
                reason: match[:reason], signed: match[:signed])
            end
            return render json: controls.merge(incidents: rows, next_offset: (offset + PER_PAGE if matches.size > PER_PAGE))
          end

          page = scope.canonical.order(id: :desc)
          cursor = params[:before].to_s
          page = page.where("id < ?", cursor.to_i) if cursor.match?(/\A[0-9]{1,18}\z/)
          rows = page.limit(PER_PAGE + 1).to_a
          next_before = rows[-2].id if rows.size > PER_PAGE
          render json: { **controls, incidents: list_summaries(rows.first(PER_PAGE)).values, next_before: next_before, updates: updates }
        rescue ArgumentError, KeyError
          raise ActiveRecord::RecordNotFound
        end

        def list_summaries(records)
          ids = records.map(&:id)
          states = ::Incidents::SearchFacts.states(records)
          repositories = ::Incidents::SearchFacts.new(Syrus::Host::Current.user, policy).repository_slugs(ids)
          entries = ::Incidents::TimelineEntry.where(incident_id: ids)
          posted = entries.group(:incident_id).maximum(:created_at)
          edited = ::Incidents::TimelineChange.joins(:timeline_entry).merge(entries)
            .group("incident_timeline_entries.incident_id").maximum(:created_at)
          records.to_h do |record|
            activity = [ record.updated_at, posted[record.id], edited[record.id] ].compact.max
            [ record.id, summary(record).merge(
              state: states.fetch(record.id), repository_slugs: repositories[record.id].sort,
              lead_user_id: record.lead_user_id, lead_coworker_id: record.lead_coworker_id,
              last_activity_at: activity.iso8601
            ) ]
          end
        end

        def summary(record)
          {
            id: record.id, display_id: record.display_id, slug: record.slug, web_path: record.web_path,
            title: ::Incidents::SharedText.redact(record.title), level: record.level, planned: record.planned?
          }
        end
      end
    end
  end
end
