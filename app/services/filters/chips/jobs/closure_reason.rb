module Filters
  module Chips
    module Jobs
      class ClosureReason < EnumColumn
        filter_name "closure_reason"
        label "Closure reason"
        column :closure_reason
        # Labels are pre-built here, so they bypass Schema's humanizer;
        # route both halves through it so acronyms ("PR") survive.
        def self.values
          Job::ClosureReason.grouped.flat_map do |category, entries|
            entries.map do |entry|
              label = "#{Filters::Schema.humanize_value(category)} — #{Filters::Schema.humanize_value(entry.reason)}"
              { "value" => entry.reason, "label" => label }
            end
          end.freeze
        end
      end
    end
  end
end
