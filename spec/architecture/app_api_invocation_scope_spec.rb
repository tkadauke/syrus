require "rails_helper"

RSpec.describe "App API invocation confinement" do
  it "makes every app API controller either reject invocation tokens or run the scope filter" do
    controllers = Rails.application.routes.routes.filter_map do |route|
      path = route.path.spec.to_s
      controller_path = route.defaults[:controller].to_s
      next unless path.start_with?("/api/v1/app/") && controller_path.present?

      "#{controller_path}_controller".camelize.safe_constantize
    end.uniq

    missing = controllers.filter_map do |controller|
      filters = controller._process_action_callbacks.select { |callback| callback.kind == :before }.map(&:filter)
      next if filters.include?(:reject_invocation_context) || filters.include?(:enforce_invocation_context_scope)

      controller.name
    end

    expect(missing).to be_empty, <<~MSG
      App API controllers reachable by invocation-token authentication must inherit
      the invocation scope filter or explicitly reject invocation contexts: #{missing.join(', ')}
    MSG
  end
end
