require "rails_helper"

RSpec.describe "API: /api/v1/app/provider_routing_rules", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job_record(user: user, repository: repository, issue_number: 101) }

  before do
    sign_in_as(user)
    user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test")
  end

  def parse_body
    JSON.parse(response.body)
  end

  def create_rule(scope_type:, scope_id:, task_key:, provider: "codex")
    ProviderRoutingRule.create!(
      scope_type: scope_type,
      scope_id: scope_id,
      task_key: task_key,
      candidates: [ { "provider" => provider } ]
    )
  end

  it "creates, updates, and deletes user-scoped routing rules" do
    post "/api/v1/app/credentials/provider_routing_rules",
      params: {
        provider_routing_rule: {
          task_key: "ci_failure",
          candidates: [
            { provider: "codex", model: "gpt-5.2-codex", effort_level: "high" },
            { provider: "claude", model: "claude-sonnet-4-6" }
          ]
        }
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    rule = ProviderRoutingRule.find_by!(scope_type: "user", scope_id: user.id, task_key: "ci_failure")
    expect(rule.candidates).to eq([
      { "provider" => "codex", "model" => "gpt-5.2-codex", "effort_level" => "high" },
      { "provider" => "claude", "model" => "claude-sonnet-4-6" }
    ])
    expect(response.body).to be_empty

    patch "/api/v1/app/credentials/provider_routing_rules/#{rule.id}",
      params: {
        provider_routing_rule: {
          task_key: "default",
          candidates: [ { provider: "codex" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    expect(rule.reload.task_key).to eq("default")
    expect(rule.candidates).to eq([ { "provider" => "codex" } ])
    expect(rule.trigger).to eq("type" => "default")
    expect(rule.action).to eq("strategy" => "fallback_order", "candidates" => [ { "provider" => "codex" } ])

    delete "/api/v1/app/credentials/provider_routing_rules/#{rule.id}"

    expect(response).to have_http_status(:no_content)
    expect(ProviderRoutingRule.where(id: rule.id)).to be_empty
  end

  it "creates repository-scoped rules for repository admins" do
    post "/api/v1/app/repositories/#{repository.id}/provider_routing_rules",
      params: {
        provider_routing_rule: {
          task_key: "initial",
          candidates: [ { provider: "codex", effort_level: "medium" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    rule = ProviderRoutingRule.find_by!(scope_type: "repository", scope_id: repository.id, task_key: "initial")
    expect(rule.candidates).to eq([ { "provider" => "codex", "effort_level" => "medium" } ])
  end

  it "round-trips panel actions through the rules API" do
    post "/api/v1/app/repositories/#{repository.id}/provider_routing_rules",
      params: {
        provider_routing_rule: {
          trigger: { type: "step", kind: "security_review" },
          action: {
            type: "route",
            strategy: "panel",
            candidates: [ { provider: "claude" }, { provider: "codex" } ],
            consensus: { at_least: 2 },
            on_unavailable: "hold",
            min_members: 2
          }
        }
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    action = ProviderRoutingRule.find_by!(scope_type: "repository", scope_id: repository.id).serialized_action
    expect(action).to include(
      "strategy" => "panel",
      "consensus" => { "at_least" => 2 },
      "on_unavailable" => "hold",
      "min_members" => 2
    )
  end

  it "creates, updates, and deletes job-scoped override rules for writable jobs" do
    post "/api/v1/app/jobs/#{job.id}/provider_routing_rules",
      params: {
        provider_routing_rule: {
          trigger: { type: "step", kind: "implement" },
          conditions: { workflow_trigger_kind: [ "initial" ] },
          action: { strategy: "fallback_order", candidates: [ { provider: "codex", model: "gpt-5.2-codex" } ] }
        }
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    rule = ProviderRoutingRule.find_by!(scope_type: "job", scope_id: job.id)
    expect(rule.repository_id).to eq(repository.id)
    expect(rule.user_id).to eq(user.id)
    expect(rule.trigger).to eq("type" => "step", "kind" => "implement")

    patch "/api/v1/app/jobs/#{job.id}/provider_routing_rules/#{rule.id}",
      params: {
        provider_routing_rule: {
          trigger: { type: "chat_role", role: AgentRole::CHAT_CODING },
          candidates: [ { provider: "claude" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(rule.reload.trigger).to eq("type" => "step", "kind" => "implement")

    patch "/api/v1/app/jobs/#{job.id}/provider_routing_rules/#{rule.id}",
      params: {
        provider_routing_rule: {
          trigger: { type: "chat_role", role: AgentRole::CHAT_CODING },
          conditions: {},
          candidates: [ { provider: "claude" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    expect(rule.reload.trigger).to eq("type" => "chat_role", "role" => AgentRole::CHAT_CODING)

    delete "/api/v1/app/jobs/#{job.id}/provider_routing_rules/#{rule.id}"

    expect(response).to have_http_status(:no_content)
    expect(ProviderRoutingRule.where(id: rule.id)).to be_empty
  end

  describe "partial updates" do
    def routed_rule(**attrs)
      ProviderRoutingRule.create!(
        scope_type: "user",
        scope_id: user.id,
        task_key: "ci_failure",
        trigger: { type: "step", kind: "implement" },
        conditions: { workflow_trigger_kind: [ "initial" ] },
        action: {
          strategy: "fallback_order",
          candidates: [ { provider: "claude" }, { provider: "codex", model: "gpt-5.2-codex" } ]
        },
        **attrs
      )
    end

    def routing_snapshot(rule)
      rule.reload.attributes.slice("task_key", "trigger", "conditions", "action", "candidates")
    end

    it "changes only enabled when the request sends only enabled" do
      rule = routed_rule(enabled: false)
      before = routing_snapshot(rule)

      patch "/api/v1/app/credentials/provider_routing_rules/#{rule.id}", params: { enabled: true }, as: :json

      expect(response).to have_http_status(:no_content)
      expect(rule.reload.enabled).to be(true)
      expect(routing_snapshot(rule)).to eq(before)
      expect(rule.action_candidates.map { |candidate| candidate["provider"] }).to eq(%w[claude codex])

      patch "/api/v1/app/credentials/provider_routing_rules/#{rule.id}",
        params: { provider_routing_rule: { enabled: false } }, as: :json

      expect(response).to have_http_status(:no_content)
      expect(rule.reload.enabled).to be(false)
      expect(routing_snapshot(rule)).to eq(before)
    end

    it "keeps omitted fields on the job-scoped route" do
      rule = ProviderRoutingRule.create!(
        scope_type: "job",
        scope_id: job.id,
        task_key: "default",
        conditions: { workflow_trigger_kind: [ "initial" ] },
        action: { strategy: "fallback_order", candidates: [ { provider: "claude" }, { provider: "codex" } ] }
      )
      before = routing_snapshot(rule)

      patch "/api/v1/app/jobs/#{job.id}/provider_routing_rules/#{rule.id}", params: { enabled: false }, as: :json

      expect(response).to have_http_status(:no_content)
      expect(rule.reload.enabled).to be(false)
      expect(routing_snapshot(rule)).to eq(before)
    end

    it "still replaces the route when the request sends an explicit candidate list" do
      rule = routed_rule

      patch "/api/v1/app/credentials/provider_routing_rules/#{rule.id}",
        params: { provider_routing_rule: { candidates: [ { provider: "codex" } ] } }, as: :json

      expect(response).to have_http_status(:no_content)
      rule.reload
      expect(rule.action).to eq("strategy" => "fallback_order", "candidates" => [ { "provider" => "codex" } ])
      expect(rule.candidates).to eq([ { "provider" => "codex" } ])
      expect(rule.trigger).to eq("type" => "step", "kind" => "implement")
      expect(rule.conditions).to eq("workflow_trigger_kind" => [ "initial" ])
      expect(rule.task_key).to eq("ci_failure")
    end

    it "clears conditions only when the request sends them empty" do
      rule = routed_rule

      patch "/api/v1/app/credentials/provider_routing_rules/#{rule.id}",
        params: { provider_routing_rule: { conditions: {} } }, as: :json

      expect(response).to have_http_status(:no_content)
      expect(rule.reload.conditions).to eq({})
      expect(rule.action_candidates.map { |candidate| candidate["provider"] }).to eq(%w[claude codex])
    end
  end

  it "returns inherited context for repository and job scopes" do
    user_rule = create_rule(scope_type: "user", scope_id: user.id, task_key: "default")
    repository_rule = create_rule(scope_type: "repository", scope_id: repository.id, task_key: "initial", provider: "claude")
    job_rule = create_rule(scope_type: "job", scope_id: job.id, task_key: "ci_failure")

    get "/api/v1/app/repositories/#{repository.id}/provider_routing_rules"

    expect(response).to have_http_status(:ok)
    repository_body = parse_body
    expect(repository_body.fetch("scope")).to include("type" => "repository", "id" => repository.id)
    expect(repository_body.fetch("provider_routing_rules")).to include(include("id" => repository_rule.id))
    expect(repository_body).not_to have_key("provider_routing_options")
    expect(repository_body.fetch("inherited_provider_routing_context")).to contain_exactly(
      include("scope_type" => "user", "scope_id" => user.id, "rules" => include(include("id" => user_rule.id)))
    )

    get "/api/v1/app/jobs/#{job.id}/provider_routing_rules"

    expect(response).to have_http_status(:ok)
    job_body = parse_body
    expect(job_body.fetch("provider_routing_rules")).to include(include("id" => job_rule.id))
    expect(job_body.fetch("inherited_provider_routing_context")).to match(
      [
        include("scope_type" => "repository", "scope_id" => repository.id, "rules" => include(include("id" => repository_rule.id))),
        include("scope_type" => "user", "scope_id" => user.id, "rules" => include(include("id" => user_rule.id)))
      ]
    )
  end

  it "atomically reorders rules within a scope and rejects ids from another scope" do
    first = create_rule(scope_type: "user", scope_id: user.id, task_key: "default")
    second = create_rule(scope_type: "user", scope_id: user.id, task_key: "initial")
    repository_rule = create_rule(scope_type: "repository", scope_id: repository.id, task_key: "ci_failure")

    patch "/api/v1/app/credentials/provider_routing_rules/reorder",
      params: { provider_routing_rule_ids: [ second.id, first.id ] },
      as: :json

    expect(response).to have_http_status(:no_content)
    expect(first.reload.position).to eq(2)
    expect(second.reload.position).to eq(1)
    expect(response.body).to be_empty

    patch "/api/v1/app/credentials/provider_routing_rules/reorder",
      params: { provider_routing_rule_ids: [ first.id, repository_rule.id ] },
      as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(first.reload.position).to eq(2)
    expect(second.reload.position).to eq(1)
  end

  it "serializes and updates enabled route-or-hold rules while reordering every rule" do
    enabled = create_rule(scope_type: "user", scope_id: user.id, task_key: "default")
    disabled = create_rule(scope_type: "user", scope_id: user.id, task_key: "initial")

    patch "/api/v1/app/credentials/provider_routing_rules/#{disabled.id}",
      params: { provider_routing_rule: { enabled: false, trigger: { type: "default" }, action: { type: "hold", reason: "Paused by policy" } } }, as: :json

    expect(response).to have_http_status(:no_content)
    expect(disabled.reload).to have_attributes(enabled: false, action: { "type" => "hold", "reason" => "Paused by policy" }, candidates: [])

    patch "/api/v1/app/credentials/provider_routing_rules/reorder", params: { provider_routing_rule_ids: [ disabled.id ] }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(ProviderRoutingRule.where(scope_type: "user", scope_id: user.id).order(:position).pluck(:id)).to eq([ enabled.id, disabled.id ])

    patch "/api/v1/app/credentials/provider_routing_rules/reorder", params: { provider_routing_rule_ids: [ disabled.id, enabled.id ] }, as: :json
    expect(response).to have_http_status(:no_content)
    expect(ProviderRoutingRule.where(scope_type: "user", scope_id: user.id).order(:position).pluck(:id)).to eq([ disabled.id, enabled.id ])
  end

  it "applies ordered user rules, repository overrides, and job overrides to the job routing editor payload" do
    post "/api/v1/app/credentials/provider_routing_rules",
      params: { provider_routing_rule: { trigger: { type: "default" }, action: { strategy: "fallback_order", name: "My Claude default", candidates: [ { provider: "claude" } ] } } },
      as: :json
    expect(response).to have_http_status(:no_content)
    user_default_rule = ProviderRoutingRule.where(scope_type: "user", scope_id: user.id).detect { |rule| rule.action["name"] == "My Claude default" }

    post "/api/v1/app/credentials/provider_routing_rules",
      params: { provider_routing_rule: { trigger: { type: "step", kind: "implement" }, action: { strategy: "fallback_order", name: "My Codex implementation", candidates: [ { provider: "codex" } ] } } },
      as: :json
    expect(response).to have_http_status(:no_content)
    user_implement_rule = ProviderRoutingRule.where(scope_type: "user", scope_id: user.id).detect { |rule| rule.action["name"] == "My Codex implementation" }

    patch "/api/v1/app/credentials/provider_routing_rules/reorder",
      params: { provider_routing_rule_ids: [ user_implement_rule.id, user_default_rule.id ] },
      as: :json
    expect(response).to have_http_status(:no_content)
    expect(ProviderRoutingRule.where(scope_type: "user", scope_id: user.id).order(:position).pluck(:id)).to eq([ user_implement_rule.id, user_default_rule.id ])

    post "/api/v1/app/repositories/#{repository.id}/provider_routing_rules",
      params: { provider_routing_rule: { trigger: { type: "default" }, action: { strategy: "fallback_order", name: "Repository Claude override", candidates: [ { provider: "claude" } ] } } },
      as: :json
    expect(response).to have_http_status(:no_content)
    repository_rule = ProviderRoutingRule.find_by!(scope_type: "repository", scope_id: repository.id)

    post "/api/v1/app/jobs/#{job.id}/provider_routing_rules",
      params: { provider_routing_rule: { trigger: { type: "default" }, action: { strategy: "fallback_order", name: "Job Codex override", candidates: [ { provider: "codex", effort_level: "high" } ] } } },
      as: :json
    expect(response).to have_http_status(:no_content)
    job_rule = ProviderRoutingRule.find_by!(scope_type: "job", scope_id: job.id)

    get "/api/v1/app/jobs/#{job.id}/provider_routing_rules"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("job", "provider_routing_rules")).to include(include("id" => job_rule.id, "scope_type" => "job"))
    expect(body.dig("job", "inherited_provider_routing_context")).to include(
      include("scope_type" => "user", "rules" => include(include("id" => user_implement_rule.id))),
      include("scope_type" => "repository", "rules" => include(include("id" => repository_rule.id)))
    )
    expect(body.dig("job", "provider_routing_resolution")).to include(
      "source_scope" => "job",
      "reason" => "matched_rule",
      "matched_rule" => include("id" => job_rule.id),
      "final_action" => include("candidates" => [ include("provider" => "codex", "effort_level" => "high") ])
    )
  end

  it "returns validation failures for unknown triggers and providers" do
    post "/api/v1/app/credentials/provider_routing_rules",
      params: {
        provider_routing_rule: {
          trigger: { type: "step", kind: "not_a_step" },
          candidates: [ { provider: "not-a-provider" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed")
    expect(parse_body.dig("error", "message")).to include("step kind must be agentic")
    expect(parse_body.dig("error", "message")).to include("unknown provider")
  end

  it "localizes interpolated validation failures without changing the machine code" do
    user.update!(locale: "de")

    post "/api/v1/app/credentials/provider_routing_rules",
      params: { provider_routing_rule: { trigger: { type: "unknown" }, candidates: [ { provider: "unknown" } ] } },
      as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to include("unbekannten Typ \"unknown\"")
    expect(parse_body.dig("error", "message")).to include("unbekannten Anbieter \"unknown\"")
  end

  it "localizes reorder errors in Latin while preserving the response shape" do
    user.update!(locale: "la")
    create_rule(scope_type: "user", scope_id: user.id, task_key: "default")

    patch "/api/v1/app/credentials/provider_routing_rules/reorder",
      params: { provider_routing_rule_ids: [] }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(parse_body.dig("error", "message")).to eq("ID regularum omnibus regulis huius ambitus semel exacte congruere debent.")
  end

  it "requires write access for job-scoped mutations" do
    reader = Factories.user
    repository.repository_memberships.create!(user: reader, role: "read")
    sign_in_as(reader)

    post "/api/v1/app/jobs/#{job.id}/provider_routing_rules",
      params: {
        provider_routing_rule: {
          candidates: [ { provider: "codex" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:forbidden)
    expect(ProviderRoutingRule.where(scope_type: "job", scope_id: job.id)).to be_empty
  end

  it "exposes job kinds, repositories, and the time zone for the condition editor" do
    repository
    get "/api/v1/app/credentials/options"

    conditions = parse_body.dig("options", "provider_routing_options", "conditions")
    expect(conditions.fetch("job_kinds").map { |entry| entry["value"] }).to eq(Job::Kind.user_facing_values)
    expect(conditions.fetch("repositories")).to include(include("id" => repository.id, "owner" => repository.owner, "name" => repository.name))
    expect(conditions.fetch("time_zone")).to eq(Time.zone.name)
  end

  it "exposes the current per-provider usage reading for the usage condition hint" do
    observed = Time.current.iso8601
    availability = { "codex" => { "state" => "available", "usage" => { "remaining_percent" => 20.0, "observed_at" => observed } }, "claude" => nil }
    allow(App::ProviderAvailability).to receive(:all_for_user).and_return(availability)

    get "/api/v1/app/credentials/options"

    usage = parse_body.dig("options", "provider_routing_options", "conditions", "provider_usage")
    expect(usage).to eq([ { "provider" => "codex", "state" => "available", "remaining_percent" => 20.0, "observed_at" => observed } ])
  end

  it "exposes trigger and condition options from live registries" do
    workflow_kind_provider = Class.new do
      include Syrus::Plugin::WorkflowKinds

      def self.trigger_kinds
        [
          { kind: "plugin_review", template: "Initial", label: "Plugin review", style: "bg-gray-100", retry_label: nil, feedback_kind: nil, runtime_role: "first_class" }
        ]
      end

      def self.step_kinds
        [
          { kind: "plugin_agent_step", handler: "Prepare", label: "Plugin agent step", style: "bg-gray-100", agentic: true }
        ]
      end
    end
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "provider_routing_rules_spec_plugin", version: "1.0.0", provides: { workflow_kinds: workflow_kind_provider })

    get "/api/v1/app/credentials/options"

    expect(response).to have_http_status(:ok)
    options = parse_body.dig("options", "provider_routing_options")
    expect(options.dig("triggers", "chat_roles")).to include(include("value" => AgentRole::CHAT_CODING))
    expect(options.dig("triggers", "step_kinds")).to include(
      include("value" => "implement"),
      include("value" => "security_review", "label" => "Security review"),
      include("value" => "plugin_agent_step", "label" => "Plugin agent step")
    )
    expect(options.dig("triggers", "step_kinds").count { |entry| entry["value"] == "coworker_review" }).to eq(1)
    expect(options.dig("conditions", "workflow_trigger_kinds")).to include(
      include("value" => "initial"),
      include("value" => "plugin_review", "label" => "Plugin review")
    )
    expect(options.fetch("agent_providers")).to include(include("value" => "codex"))
    expect(options.fetch("effort_levels")).to include(include("value" => "high"))
    expect(options.fetch("action_types")).to contain_exactly(
      include("value" => "route"),
      include("value" => "hold")
    )
  end

  it "does not allow non-admin repository members to mutate repository rules" do
    writer = Factories.user
    repository.repository_memberships.create!(user: writer, role: "write")
    sign_in_as(writer)

    post "/api/v1/app/repositories/#{repository.id}/provider_routing_rules",
      params: {
        provider_routing_rule: {
          task_key: "initial",
          candidates: [ { provider: "codex" } ]
        }
      },
      as: :json

    expect(response).to have_http_status(:not_found)
    expect(ProviderRoutingRule.where(scope_type: "repository", scope_id: repository.id)).to be_empty
  end

  it "returns routing rules and provider model catalog in settings payloads" do
    ProviderRoutingRule.create!(
      scope_type: "user",
      scope_id: user.id,
      task_key: "default",
      candidates: [ { "provider" => "codex" } ]
    )
    ProviderRoutingRule.create!(
      scope_type: "repository",
      scope_id: repository.id,
      task_key: "ci_failure",
      candidates: [ { "provider" => "claude" } ]
    )

    get "/api/v1/app/credentials/provider_routing_rules"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("provider_routing_rules")).to include(include("task_key" => "default"))

    get "/api/v1/app/credentials/options"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("options", "provider_routing_options", "agent_providers")).to include(
      include("value" => "codex", "models" => include(include("id" => "gpt-5.2-codex")))
    )

    get "/api/v1/app/repositories/#{repository.id}/edit"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("provider_routing_rules")).to include(include("task_key" => "ci_failure"))
    expect(parse_body.fetch("inherited_provider_routing_context")).to include(
      include("scope_type" => "user", "label" => "User defaults", "rules" => include(include("task_key" => "default")))
    )
    expect(parse_body.dig("provider_routing_options", "agent_providers")).to include(
      include("value" => "claude", "models" => include(include("id" => "claude-sonnet-4-6")))
    )
  end

  describe "POST explain" do
    let(:target) { Factories.job_record(user: user, repository: repository, issue_number: 202) }

    def rule_trace
      parse_body.fetch("scope_precedence").flat_map { |scope| scope.fetch("rules") }
    end

    it "explains the winning user rule for an accessible Job" do
      rule = create_rule(scope_type: "user", scope_id: user.id, task_key: "implement")

      post "/api/v1/app/credentials/provider_routing_rules/explain",
        params: { target_job_id: target.id, task_key: "implement" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("job_id")).to eq(target.id)
      expect(rule_trace).to include(include("id" => rule.id, "outcome" => "matched_winner"))
      expect(parse_body.dig("winning_decision", "matched_rule", "id")).to eq(rule.id)
    end

    it "accepts a Job slug and explains from repository and job scopes" do
      rule = create_rule(scope_type: "repository", scope_id: repository.id, task_key: "implement")

      post "/api/v1/app/repositories/#{repository.id}/provider_routing_rules/explain",
        params: { target_job_id: "JOB-#{target.id}", task_key: "implement" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(rule_trace).to include(include("id" => rule.id, "outcome" => "matched_winner"))

      post "/api/v1/app/jobs/#{job.id}/provider_routing_rules/explain",
        params: { target_job_id: target.id, task_key: "implement" }, as: :json
      expect(response).to have_http_status(:ok)
    end

    it "reports a rule skipped because its workflow trigger condition failed" do
      rule = ProviderRoutingRule.create!(
        scope_type: "user", scope_id: user.id, task_key: "implement",
        conditions: { "workflow_trigger_kind" => [ "ci_failure" ] },
        candidates: [ { "provider" => "codex" } ]
      )

      post "/api/v1/app/credentials/provider_routing_rules/explain",
        params: { target_job_id: target.id, task_key: "implement", workflow_trigger_kind: "initial" }, as: :json

      expect(response).to have_http_status(:ok)
      trace = rule_trace.find { |entry| entry["id"] == rule.id }
      expect(trace["outcome"]).to eq("match_failed")
      expect(trace.fetch("evidence").first.dig("conditions", "workflow_trigger_kind")).to include("matched" => false)
    end

    it "returns not_found for a missing Job" do
      post "/api/v1/app/credentials/provider_routing_rules/explain",
        params: { target_job_id: 99_999_999, task_key: "implement" }, as: :json

      expect(response).to have_http_status(:not_found)
    end

    it "does not explain a Job the user cannot see" do
      other = Factories.user
      hidden = Factories.job_record(user: other, repository: Factories.repository(user: other, owner: "other", name: "hidden"), issue_number: 303)

      post "/api/v1/app/credentials/provider_routing_rules/explain",
        params: { target_job_id: hidden.id, task_key: "implement" }, as: :json

      expect(response).to have_http_status(:not_found)
    end

    it "requires a task" do
      post "/api/v1/app/credentials/provider_routing_rules/explain", params: { target_job_id: target.id }, as: :json

      expect(response).to have_http_status(:bad_request)
    end
  end
end
