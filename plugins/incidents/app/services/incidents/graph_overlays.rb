module Incidents
  # Only committed response history can close an impact interval. A proposed
  # end is a separate marker, even if it falls inside the plotted window.
  class GraphOverlays
    def self.capture(incident)
      periods = ResponseHistory.new(incident).payload.fetch(:intervals)
      markers = periods.flat_map.with_index do |period, index|
        times = period.slice(:started_at, :detected_at, :mitigated_at, :impact_ended_at)
        times[:detected_at] = incident.intake&.dig("detected_at") if index.zero?
        times.filter_map do |key, value|
          next if value.blank?

          marker = { "kind" => key.to_s, "at" => value }
          marker["end"] = times[:impact_ended_at] if key == :started_at && times[:impact_ended_at].present?
          marker
        end
      end
      DecisionRequest.pending.where(incident:, action: %w[resolve reopen]).pluck(:proposal).each do |proposal|
        proposal.slice("started_at", "detected_at", "impact_ended_at").each do |key, value|
          markers << { "kind" => key, "at" => value, "pending" => true } if value.present?
        end
      end
      markers
    end
  end
end
