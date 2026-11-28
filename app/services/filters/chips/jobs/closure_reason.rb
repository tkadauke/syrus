module Filters
  module Chips
    module Jobs
      class ClosureReason < EnumColumn
        filter_name "closure_reason"
        label "Closure reason"
        column :closure_reason
        def self.values
          Job::ClosureReason.grouped.flat_map do |category, entries|
            entries.map { |entry| { "value" => entry.reason, "label" => "#{category.humanize} — #{entry.reason.humanize}" } }
          end.freeze
        end
      end
    end
  end
end
