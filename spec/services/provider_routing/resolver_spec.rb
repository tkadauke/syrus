require "rails_helper"

RSpec.describe ProviderRouting::Resolver do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  before do
    allow(AgentProviders.for("claude")).to receive(:available_models).and_return([])
    allow(AgentProviders.for("codex")).to receive(:available_models).and_return([])
  end

  def resolve(job, task_key: "ci_failure")
    described_class.call(job: job, task_key: task_key)
  end

  def candidate(provider:, model: nil, effort_level: nil)
    described_class::Candidate.new(provider: provider, model: model, effort_level: effort_level)
  end

  def workflow_kind_provider(step: [], trigger: [])
    Class.new do
      include Syrus::Plugin::WorkflowKinds

      define_singleton_method(:step_kinds) { step }
      define_singleton_method(:trigger_kinds) { trigger }
    end
  end

  describe "1. job explicit override" do
    it "returns a single candidate built from the job's own provider/model/effort_level, ignoring every rule" do
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "ci_failure", candidates: [ { "provider" => "codex" } ])

      job = Factories.job_record(
        repository: repository,
        user: user,
        job_provider_setting: "claude",
        agent_provider: "claude",
        model: "sonnet",
        effort_level: "high"
      )

      expect(resolve(job)).to eq([ candidate(provider: "claude", model: "sonnet", effort_level: "high") ])
    end

    it "does not apply when job_provider_setting is the default sentinel" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      expect(resolve(job)).to eq(described_class::HARDCODED_FALLBACK)
    end

    it "uses the pinned job_provider_setting once an operator repins the job" do
      # switch_job_provider_setting! keeps the presentation column in sync, but
      # ProviderRouting::Resolver still resolves through workflow_agent_provider
      # so job_provider_setting remains the source of truth for the override.
      job = Factories.job_record(
        repository: repository,
        user: user,
        job_provider_setting: "claude",
        agent_provider: "claude",
        model: "sonnet",
        effort_level: "high"
      )

      job.switch_job_provider_setting!("codex")

      expect(job.agent_provider).to eq("codex")
      expect(resolve(job)).to eq([ candidate(provider: "codex") ])
    end

    it "repins the account on provider-paused workflows that have not started" do
      job = Factories.job_record(
        repository: repository,
        user: user,
        job_provider_setting: "claude",
        agent_provider: "claude",
        state: "queued"
      )
      workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
      workflow.update!(agent_provider: "claude", provider_account: user.default_provider_account("claude"))
      workflow.work_unit.update!(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::ProviderAvailability::REASON
      )

      job.switch_job_provider_setting!("codex")

      expect(workflow.reload).to have_attributes(
        agent_provider: "codex",
        provider_account: user.default_provider_account("codex")
      )
    end
  end

  describe "2. repository rule, exact task_key" do
    it "wins over a later repository default-task rule and every user-scoped rule" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, position: 2, task_key: "default", candidates: [ { "provider" => "codex" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "ci_failure", candidates: [ { "provider" => "agy" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "agy" } ])
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        position: 1,
        task_key: "ci_failure",
        candidates: [ { "provider" => "claude", "model" => "sonnet" }, { "provider" => "codex" } ]
      )

      expect(resolve(job)).to eq([
        candidate(provider: "claude", model: "sonnet"),
        candidate(provider: "codex")
      ])
    end
  end

  describe "inside a memoized request" do
    it "reads each scope's rules once and still sees a rule the request writes" do
      job = Factories.job(repository: repository, user: user, job_provider_setting: "default")
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, position: 2, task_key: "ci_failure", candidates: [ { "provider" => "codex" } ])
      rule_reads = 0
      counter = ->(*, payload) { rule_reads += 1 if payload[:sql].to_s.match?(/FROM [`"]provider_routing_rules[`"]/) && !payload[:cached] }

      resolutions = RequestLookupMemo.with do
        first = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { 2.times.map { resolve(job) } }
        ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, position: 1, task_key: "ci_failure", candidates: [ { "provider" => "claude" } ])
        [ *first, resolve(job) ]
      end

      expect(resolutions).to eq([ [ candidate(provider: "codex") ], [ candidate(provider: "codex") ], [ candidate(provider: "claude") ] ])
      expect(rule_reads).to be <= 3, "routing rules were read #{rule_reads} times for two resolutions of one Job"
    end
  end

  describe "ordered scoped rules" do
    it "returns a distinct panel resolution while preserving ordered members" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")
      rule = ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        trigger: { type: "step", kind: "adversarial_review" },
        action: {
          strategy: "panel",
          candidates: [ { provider: "codex", effort_level: "high" }, { provider: "claude" } ],
          consensus: { at_least: 2 }, on_unavailable: "hold", min_members: 2
        }
      )

      resolution = described_class.resolve(job: job, task_key: "adversarial_review")

      expect(resolution).to be_panel
      expect(resolution.members).to eq([ candidate(provider: "codex", effort_level: "high"), candidate(provider: "claude") ])
      expect(resolution.consensus).to eq("at_least" => 2)
      expect(resolution.explanation.fetch("final_action")).to include("strategy" => "panel", "on_unavailable" => "hold")
      expect(resolution.matched_rule).to eq(rule)
      expect {
        described_class.call(job: job, task_key: "adversarial_review")
      }.to raise_error(described_class::PanelResolutionRequired)
    end

    it "skips disabled rules without changing their positions" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")
      disabled = ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, position: 1, enabled: false, task_key: "ci_failure", candidates: [ { "provider" => "codex" } ])
      enabled = ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, position: 2, task_key: "ci_failure", candidates: [ { "provider" => "claude" } ])

      resolution = described_class.resolve(job: job, task_key: "ci_failure")

      expect(resolution.matched_rule).to eq(enabled)
      expect(resolution.candidates).to eq([ candidate(provider: "claude") ])
      expect(disabled.reload.position).to eq(1)
    end

    it "returns a terminal structured hold decision without falling through to broader scopes" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")
      hold = ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "ci_failure", candidates: [], action: { type: "hold", reason: "Await capacity" })
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "ci_failure", candidates: [ { "provider" => "claude" } ])

      resolution = described_class.resolve(job: job, task_key: "ci_failure")

      expect(resolution).to be_held
      expect(resolution.candidates).to eq([])
      expect(resolution.matched_rule).to eq(hold)
      expect(resolution.reason).to eq("matched_hold")
      expect(resolution.decision).to eq("status" => "held", "failure" => false, "reason" => "Await capacity")
      expect(resolution.explanation.fetch("decision")).to eq(resolution.decision)
      expect(resolution.explanation.fetch("final_action")).to eq("type" => "hold", "reason" => "Await capacity")
    end

    it "uses the first matching repository-scoped rule by position" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        position: 2,
        trigger: { type: "legacy_task", task_key: "ci_failure" },
        action: { strategy: "fallback_order", candidates: [ { provider: "claude" } ] }
      )
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        position: 1,
        trigger: { type: "legacy_task", task_key: "ci_failure" },
        conditions: { job_metadata: { priorities: [ "medium" ] } },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )

      expect(resolve(job)).to eq([ candidate(provider: "codex") ])
    end

    it "returns a structured explanation for the first matching rule" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default", priority: "medium")
      rule = ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        position: 1,
        trigger: { type: "step", kind: "implement" },
        conditions: {
          workflow_trigger_kind: [ "initial" ],
          job_metadata: { priorities: [ "medium" ] }
        },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex", model: "gpt-5" } ] }
      )

      resolution = described_class.resolve(
        job: job,
        task_key: "implement",
        trigger: { type: "step", kind: "implement" },
        workflow_trigger_kind: "initial"
      )

      expect(resolution.candidates).to eq([ candidate(provider: "codex", model: "gpt-5") ])
      expect(resolution.explanation).to include(
        "source_scope" => "repository",
        "source_id" => repository.id,
        "fallback" => false,
        "reason" => "matched_rule",
        "matched_rule" => include(
          "id" => rule.id,
          "scope_type" => "repository",
          "position" => 1
        ),
        "condition_results" => include(
          "matched" => true,
          "trigger" => include("matched" => true),
          "conditions" => include(
            "workflow_trigger_kind" => include("matched" => true, "actual" => "initial"),
            "job_metadata" => include("matched" => true)
          )
        ),
        "final_action" => include(
          "strategy" => "fallback_order",
          "candidates" => [ { provider: "codex", model: "gpt-5" }.stringify_keys ]
        )
      )
    end

    it "lets job-scoped rules override repository and user rules" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "ci_failure", candidates: [ { "provider" => "claude" } ])
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "ci_failure", candidates: [ { "provider" => "codex" } ])
      ProviderRoutingRule.create!(
        scope_type: "job",
        scope_id: job.id,
        job_id: job.id,
        repository_id: repository.id,
        user_id: user.id,
        task_key: "ci_failure",
        candidates: [ { "provider" => "agy" } ]
      )

      expect(resolve(job)).to eq([ candidate(provider: "agy") ])
    end

    it "matches chat role triggers against the actual invocation role" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")
      ProviderRoutingRule.create!(
        scope_type: "user",
        scope_id: user.id,
        trigger: { type: "chat_role", role: AgentRole::CHAT_CODING },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )

      expect(described_class.call(
        job: job,
        task_key: AgentRole::CHAT_CODING
      )).to eq([ candidate(provider: "codex") ])
    end

    it "matches plugin-provided agentic step kinds" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "provider_routing_resolver_spec",
        version: "1.0.0",
        provides: {
          workflow_kinds: workflow_kind_provider(step: [
            { kind: "plugin_agent_step", handler: "Implement", label: "Plugin agent step", style: "bg-gray-100", agentic: true }
          ])
        }
      )
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        trigger: { type: "step", kind: "plugin_agent_step" },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )

      expect(described_class.call(
        job: job,
        task_key: "plugin_agent_step"
      )).to eq([ candidate(provider: "codex") ])
    end

    it "matches structured step triggers and workflow trigger conditions" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        trigger: { type: "step", kind: "implement" },
        conditions: { workflow_trigger_kind: [ "initial" ] },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )

      expect(described_class.call(
        job: job,
        task_key: "initial",
        trigger: { type: "step", kind: "implement" },
        workflow_trigger_kind: "initial"
      )).to eq([ candidate(provider: "codex") ])
    end

    it "lets an earlier default rule beat a later exact rule within the same scope" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        position: 1,
        trigger: { type: "default" },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        position: 2,
        trigger: { type: "legacy_task", task_key: "ci_failure" },
        action: { strategy: "fallback_order", candidates: [ { provider: "claude" } ] }
      )

      expect(resolve(job)).to eq([ candidate(provider: "codex") ])
    end

    it "does not treat the task key as workflow context for workflow trigger conditions" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        trigger: { type: "step", kind: "implement" },
        conditions: { workflow_trigger_kind: [ "initial" ] },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )

      expect(described_class.call(
        job: job,
        task_key: "implement",
        trigger: { type: "step", kind: "implement" }
      )).to eq(described_class::HARDCODED_FALLBACK)
    end
  end

  describe "3. repository rule, default task_key" do
    it "is used when no exact-task_key repository rule exists, and wins over user-scoped rules" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "ci_failure", candidates: [ { "provider" => "agy" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "agy" } ])
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "default", candidates: [ { "provider" => "codex" } ])

      expect(resolve(job)).to eq([ candidate(provider: "codex") ])
    end
  end

  describe "4. user rule, exact task_key" do
    it "is used when neither repository rule exists, and wins over the user's default-task rule" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, position: 2, task_key: "default", candidates: [ { "provider" => "codex" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, position: 1, task_key: "ci_failure", candidates: [ { "provider" => "agy" } ])

      expect(resolve(job)).to eq([ candidate(provider: "agy") ])
    end
  end

  describe "5. user rule, default task_key" do
    it "is used when no more specific rule exists at any scope" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "agy" } ])

      expect(resolve(job)).to eq([ candidate(provider: "agy") ])
    end
  end

  describe "6. hardcoded fallback" do
    it "returns a single claude candidate when no override or rule applies at any scope" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      expect(resolve(job)).to eq([ candidate(provider: "claude") ])
    end

    it "ignores rules scoped to a different repository or user" do
      other_user = Factories.user
      other_repository = Factories.repository(user: other_user)
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: other_repository.id, task_key: "default", candidates: [ { "provider" => "codex" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: other_user.id, task_key: "default", candidates: [ { "provider" => "agy" } ])

      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      expect(resolve(job)).to eq(described_class::HARDCODED_FALLBACK)
    end
  end

  describe "task_key scoping" do
    it "is keyed per task -- a rule for one task_key does not leak into a resolve for a different task_key" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "rebase", candidates: [ { "provider" => "codex" } ])

      expect(resolve(job, task_key: "pr_comment")).to eq(described_class::HARDCODED_FALLBACK)
      expect(resolve(job, task_key: "rebase")).to eq([ candidate(provider: "codex") ])
    end
  end

  describe "user scope resolution" do
    it "resolves the user-scoped rule against the job's owner_user, not the creating user, when they differ" do
      owner = Factories.user
      job = Factories.job_record(repository: repository, user: user, owner_user: owner, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "user", scope_id: owner.id, task_key: "default", candidates: [ { "provider" => "agy" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "codex" } ])

      expect(resolve(job)).to eq([ candidate(provider: "agy") ])
    end
  end

  describe "repository rules vs. user rules" do
    it "follows the user's rule when the repository has no routing rules" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ])

      resolution = ProviderRouting::Resolver.resolve(job: job, task_key: "implement")
      expect(resolution.candidates).to eq([ candidate(provider: "claude"), candidate(provider: "codex") ])
      expect(resolution.source_scope).to eq("user")
      expect(resolution.reason).to eq("matched_rule")
    end

    it "puts a repository default rule ahead of a user default rule without merging failover chains" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "default", candidates: [ { "provider" => "codex" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "claude" } ])

      expect(resolve(job)).to eq([ candidate(provider: "codex") ])
    end

    it "lets a task-specific repository rule override the user's default rule for that task" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "ci_failure", candidates: [ { "provider" => "agy" } ])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "claude" } ])

      expect(resolve(job)).to eq([ candidate(provider: "agy") ])
    end

    it "falls back to the user's default provider when no rule exists at any scope" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      resolution = ProviderRouting::Resolver.resolve(job: job, task_key: "implement")
      expect(resolution.source_scope).to eq("user_default_provider")
      expect(resolution.candidates.map(&:provider)).to eq([ user.agent_provider ])
    end
  end

  describe "an empty candidates array on the winning rule" do
    it "falls through to the next precedence level instead of returning an empty list" do
      job = Factories.job_record(repository: repository, user: user, job_provider_setting: "default")

      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "ci_failure", candidates: [])
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "agy" } ])

      expect(resolve(job)).to eq([ candidate(provider: "agy") ])
    end
  end
end

RSpec.describe ProviderRouting::Resolver, ".preview_provider" do
  let(:user) { Factories.user(agent_provider: "claude") }
  let(:repository) { Factories.repository(user: user) }

  it "falls back to the owner's default provider with no rules" do
    expect(described_class.preview_provider(repository: repository)).to eq("claude")
  end

  it "follows a repository routing rule" do
    ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "default", candidates: [ { "provider" => "codex" } ])

    expect(described_class.preview_provider(repository: repository)).to eq("codex")
  end
end

RSpec.describe ProviderRouting::Resolver, "dedicated coworker review" do
  it "never falls back to an unnamed provider reviewer" do
    user = Factories.user
    repository = Factories.repository(user: user)
    job = Factories.job_record(repository: repository, user: user, owner_user: user, job_provider_setting: "default")

    expect {
      described_class.resolve(job: job, task_key: "coworker_review", trigger: { type: "step", kind: "coworker_review" })
    }.to raise_error(ReviewerTargets::TargetRequired)
  end
end

RSpec.describe ProviderRoutingRule, "user condition" do
  let_it_be(:owner) { Factories.user }
  let_it_be(:member) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }

  it "matches only jobs acting for the listed users and rejects a malformed condition" do
    rule = ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "default",
      conditions: { "user" => { "ids" => [ member.id ] } }, candidates: [ { "provider" => "codex" } ])
    mine = Factories.job_record(repository: repository, user: member)
    theirs = Factories.job_record(repository: repository, user: owner)

    expect(rule.matches?(invocation: { "type" => "default" }, job: mine)).to be(true)
    expect(rule.matches?(invocation: { "type" => "default" }, job: theirs)).to be(false)

    rule.conditions = { "user" => { "ids" => "nope" } }
    expect(rule).not_to be_valid
  end
end
