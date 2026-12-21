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
  let(:admin_controller_class) do
    Class.new(Api::V1::App::Admin::BaseController) do
      def render_error(*) = false
    end
  end

  let(:user) { Factories.user(admin: true) }
  let(:repository) { Factories.repository(user:) }
  let(:own_job) { Factories.job_with_run(repository:, issue_number: 801, run_attrs: { state: "running" }) }
  let(:foreign_job) { Factories.job_with_run(repository:, issue_number: 802, run_attrs: { state: "running" }) }
  let(:own_run) { own_job.runs.first }
  let(:foreign_run) { foreign_job.runs.first }
  let(:own_chat) { ChatSession.create!(user:) }
  let(:foreign_chat) { ChatSession.create!(user:) }

  def context_for(surface)
    surface == "run" ? McpToolContext.from_run(own_run) : McpToolContext.from_chat_session(own_chat)
  end

  def controller_with(context, verb)
    controller = controller_class.new
    request = ActionController::TestRequest.create(controller.class)
    request.set_header("REQUEST_METHOD", verb == "read" ? "GET" : "POST")
    controller.set_request!(request)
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
    end
  end

  it "covers the finite route table exactly" do
    expect(cases.size).to eq(104)
    expect(cases.map { |row| row.slice("api_namespace", "resource", "scope_rule") }.uniq.size).to eq(13)
  end

  it "derives concrete controller coverage from every live app API route" do
    controllers = Rails.application.routes.routes.filter_map do |route|
      next unless route.path.spec.to_s.start_with?("/api/v1/app/")

      "#{route.defaults[:controller]}_controller".camelize.safe_constantize if route.defaults[:controller].present?
    end.uniq

    missing = controllers.reject do |controller|
      filters = controller._process_action_callbacks.select { |callback| callback.kind == :before }.map(&:filter)
      filters.include?(:reject_invocation_context) || filters.include?(:enforce_invocation_context_scope)
    end

    expect(controllers).not_to be_empty
    expect(missing).to be_empty
  end

  cases.each do |example|
    label = example.values_at("surface", "verb", "api_namespace", "resource", "scope_rule", "target").join(" ")

    it label do
      context = context_for(example.fetch("surface"))
      controller = controller_with(context, example.fetch("verb"))
      invocation_allowed = controller.send(:authorize_internal_cli_invocation)
      scoped = scope_allows?(controller, example)

      admin_allowed = if example.fetch("api_namespace") == "admin"
        admin = admin_controller_class.new
        allow(admin).to receive(:current_invocation_context).and_return(context)
        admin.send(:reject_invocation_context)
      else
        true
      end

      expect(invocation_allowed && scoped && admin_allowed).to eq(example.fetch("reaches"))
    end
  end
end
