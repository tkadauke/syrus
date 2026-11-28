require "rails_helper"

RSpec.describe "Job closure reason registration" do
  ROOTS = %w[app plugins].freeze
  CALL_PATTERN = /(?:close_with_reason!|cancel_active_runs_and_close!)\(\s*["']([^"']+)["']/.freeze

  it "uses a registered reason at every literal close call site" do
    declared = Syrus::PluginRegistry.all_plugins.flat_map do |manifest|
      Array(manifest.declarations[:workflow_kinds]).flat_map { |entry| Array(entry[:closure_reasons]).pluck(:reason) }
    end
    registered = (Job::ClosureReason.values + declared).to_set
    offenders = ROOTS.flat_map do |root|
      Dir[Rails.root.join(root, "**/*.rb")].filter_map do |path|
        reasons = File.read(path).scan(CALL_PATTERN).flatten
        unknown = reasons.reject { |reason| registered.include?(Job::ClosureReason.normalize(reason)) }
        "#{Pathname(path).relative_path_from(Rails.root)}: #{unknown.join(', ')}" if unknown.any?
      end
    end

    expect(offenders).to be_empty, "Unregistered Job closure reasons:\n#{offenders.join("\n")}"
  end
end
