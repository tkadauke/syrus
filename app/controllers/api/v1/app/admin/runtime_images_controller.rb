module Api
  module V1
    module App
      module Admin
        class RuntimeImagesController < BaseController
          def show
            render json: RuntimeImages::Health.new.snapshot
          end

          def reconcile
            RuntimeImageReconcileJob.perform_later
            AdminAction.log!(user: Current.user, action: :reconcile_runtime_images, params: {})
            render json: { queued: true }, status: :accepted
          end

          def audit
            events = RuntimeImageAuditEvent.recent_first.limit(5_000)
            rows = [ %w[id occurred_at event_type outcome digest actor details] ]
            events.each do |event|
              rows << [ event.id, event.occurred_at.iso8601, event.event_type, event.outcome,
                        event.digest, event.actor, event.details.to_json ]
            end
            csv = rows.map { |row| row.map { |value| csv_cell(value) }.join(",") }.join("\n") << "\n"
            send_data csv, filename: "runtime-image-audit-#{Time.current.to_date}.csv", type: "text/csv"
          end

          private

          def csv_cell(value)
            %Q("#{value.to_s.gsub('"', '""')}")
          end
        end
      end
    end
  end
end
