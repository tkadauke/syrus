module Filters
  module Chips
    module Jobs
      class ClosureReason < EnumColumn
        filter_name "closure_reason"
        label "Closure reason"
        column :closure_reason
        def self.values
          Job::ClosureReason.grouped.flat_map do |category, entries|
            entries.map do |entry|
              { "value" => entry.reason, "label" => "#{category.humanize} — #{Filters::Schema.humanize_value(entry.reason)}" }
            end
          end.freeze
        end
      end
    end
  end
end
