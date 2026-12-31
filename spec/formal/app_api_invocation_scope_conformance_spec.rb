require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture is the complete cross product of
# AppApiInvocationScopeOracle.routes with both invocation surfaces, targets and
# verbs. Each route rule below calls the corresponding real private controller
# method; the setup uses McpToolContext's real constructors and persisted rows.
RSpec.describe "AppApiInvocationScope model conformance" do
  cases = FormalConformance.cases("app_api_invocation_scope")

  let(:controller_class) do
    Class.new(Api::V1::App::BaseController) do
      def render_error(*) = false
    end
  end
  let_it_be(:user) { Factories.user(admin: true) }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:own_job) { Factories.job_with_run(repository:, issue_number: 801, run_attrs: { state: "running" }) }
  let_it_be(:foreign_job) { Factories.job_with_run(repository:, issue_number: 802, run_attrs: { state: "running" }) }
  let_it_be(:own_run) { own_job.runs.first }
  let_it_be(:foreign_run) { foreign_job.runs.first }
  let_it_be(:own_chat) { ChatSession.create!(user:) }
  let_it_be(:foreign_chat) { ChatSession.create!(user:) }

  def context_for(surface)
    surface == "run" ? McpToolContext.from_run(own_run) : McpToolContext.from_chat_session(own_chat)
  end

  def controller_with(context, verb, api_namespace:, klass: controller_class)
    controller = klass.new
    request = ActionController::TestRequest.create(controller.class)
    request.set_header("REQUEST_METHOD", verb == "read" ? "GET" : "POST")
    controller.set_request!(request)
    allow(controller).to receive(:render_error).and_return(false)
    if controller.controller_path.nil?
      path = api_namespace == "admin" ? "api/v1/app/admin/formal_probe" : "api/v1/app/formal_probe"
      allow(controller).to receive(:controller_path).and_return(path)
    end
    allow(controller).to receive(:current_invocation_context).and_return(context)
    controller
  end

  def target_record(resource, target)
    own = target == "own"
    case resource
    when "job" then own ? own_job : foreign_job
    when "workflow" then (own ? own_job : foreign_job).workflows.first
    when "run" then own ? own_run : foreign_run
    when "chat" then own ? own_chat : foreign_chat
    end
  end

  def relation_for(resource)
    { "job" => Job, "workflow" => Workflow, "run" => Run }.fetch(resource).all
  end

  def scope_allows?(controller, example)
    resource = example.fetch("resource")
    target = target_record(resource, example.fetch("target"))

    case example.fetch("scope_rule")
    when "relation"
      controller.send(:restrict_invocation_relation, relation_for(resource)).exists?(target.id)
    when "parameter"
      controller.params = ActionController::Parameters.new("#{resource}_id" => target.id)
      !controller.send(:disallowed_invocation_param?, controller.send(:current_invocation_context))
    when "chat"
      controller.send(:invocation_scoped_chat_scope, ChatSession.all).exists?(target.id)
    when "none"
      true
    when "deny"
      false
    end
  end

  def reaches?(example, klass: controller_class)
    context = context_for(example.fetch("surface"))
    controller = controller_with(context, example.fetch("verb"), api_namespace: example.fetch("api_namespace"), klass:)
    context_scope_allowed = controller.send(:enforce_invocation_context_scope)
    invocation_allowed = controller.send(:authorize_internal_cli_invocation)
    scoped = scope_allows?(controller, example)

    admin_allowed = !controller.respond_to?(:reject_invocation_context, true) ||
      controller.send(:reject_invocation_context)

    !!(context_scope_allowed && invocation_allowed && scoped && admin_allowed)
  end

  def concrete_route_rules(route)
    controller = route.defaults.fetch(:controller)
    return [ [ "admin", "other", "none" ] ] if controller.start_with?("api/v1/app/admin/")

    klass = "#{controller}_controller".camelize.safe_constantize
    filters = klass._process_action_callbacks.select { |callback| callback.kind == :before }.map(&:filter)
    return [ [ "app", "other", "deny" ] ] if filters.include?(:reject_invocation_context)

    path = route.path.spec.to_s
    parameter_resources = %w[job workflow run chat].select { |resource| path.include?(":#{resource}_id") }
    return parameter_resources.map { |resource| [ "app", resource, "parameter" ] } if parameter_resources.any?

    case controller
    when "api/v1/app/jobs" then [ [ "app", "job", "relation" ] ]
    when "api/v1/app/workflows" then [ [ "app", "workflow", "relation" ] ]
    when "api/v1/app/chats" then [ [ "app", "chat", "chat" ] ]
    else [ [ "app", "other", "none" ] ]
    end
  end

  it "covers the finite route table exactly" do
    records = %w[job workflow run]
    routes = cases.group_by { |row| row.fetch("api_namespace") }
    expect_input_coverage(routes.fetch("admin"), resource: records + %w[chat other], scope_rule: [ "none" ],
      surface: %w[run chat], target: %w[own foreign], verb: %w[read mutate])
    rules = { "relation" => records, "parameter" => records + [ "chat" ], "chat" => [ "chat" ],
              "none" => [ "other" ], "deny" => [ "other" ] }
    expect_input_coverage(routes.fetch("app"), resource: records + %w[chat other], scope_rule: rules.keys,
      surface: %w[run chat], target: %w[own foreign], verb: %w[read mutate]) do |row|
      rules.fetch(row.fetch("scope_rule")).include?(row.fetch("resource"))
    end
  end

  # The route-wide proof never changes plugin enablement, but the test default
  # (a zero TTL) re-reads every PluginRecord row on each provider lookup, which
  # a controller walk over all routes repeats thousands of times. Hold the
  # production-style cache for the example; it is cleared on the way out.
  around do |example|
    if example.metadata[:cache_plugin_records]
      Syrus::PluginRegistry.with_plugin_record_cache_ttl(60) { example.run }
    else
      example.run
    end
  end

  it "generates and exercises scope cases for every live app API route", :cache_plugin_records do
    routes = Rails.application.routes.routes.select do |route|
      route.defaults[:controller].to_s.start_with?("api/v1/app/")
    end
    expect(routes).not_to be_empty

    routes.each do |route|
      klass = "#{route.defaults.fetch(:controller)}_controller".camelize.safe_constantize
      expect(klass).to be_present, -> { "missing controller for #{route.defaults.inspect}" }

      filters = klass._process_action_callbacks.select { |callback| callback.kind == :before }.map(&:filter)
      expect(filters).to include(:enforce_invocation_context_scope)

      concrete_route_rules(route).each do |api_namespace, resource, scope_rule|
        %w[run chat].product(%w[own foreign], %w[read mutate]).each do |surface, target, verb|
          expected = cases.find do |row|
            row.values_at("api_namespace", "resource", "scope_rule", "surface", "target", "verb") ==
              [ api_namespace, resource, scope_rule, surface, target, verb ]
          end
          expect(expected).to be_present, -> { "unmodeled route #{route.defaults.inspect}: #{[ api_namespace, resource, scope_rule ].inspect}" }
          expect(reaches?(expected, klass:)).to eq(expected.fetch("reaches")), -> {
            "route diverged: #{route.defaults.inspect}, #{expected.inspect}"
          }
        end
      end
    end
  end

  cases.each do |example|
    label = example.values_at("surface", "verb", "api_namespace", "resource", "scope_rule", "target").join(" ")

    it label do
      expect(reaches?(example)).to eq(example.fetch("reaches"))
    end
  end
end
