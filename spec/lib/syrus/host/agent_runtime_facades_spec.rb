require "rails_helper"

RSpec.describe "Syrus::Host agent-runtime facades" do
  ALIASED_AGENT_RUNTIME = {
    AgentRecord: ::Agent,
    AgentProviderRegistry: ::AgentProviders,
    AgentProviderBase: ::AgentProviders::Base,
    AgentProviderConfigurationError: ::AgentProviders::ConfigurationError,
    AgentSessionStore: ::AgentProviders::SessionStore,
    ChatProviderBase: ::ChatProviders::Base,
    ChatProviderConfigurationError: ::ChatProviders::ConfigurationError,
    RuntimeWorkerUnavailable: ::RuntimeRelay::NoCapableWorker,
    AgentTranscript: ::ClaudeTranscript,
    AgentEventAbbreviator: ::AgentEventAbbreviator,
    AgentSidecarEnvironment: ::AgentSidecarEnvironment,
    ProviderAuthFailure: ::ProviderAuthFailure,
    ProviderUsageLimit: ::ProviderUsageLimit,
    ProviderModelUnsupported: ::ProviderModelUnsupported,
    ProviderAvailabilityEvidence: ::ProviderAvailabilityEvidence,
    ProviderRateLimitEvidence: ::ProviderRateLimitEvidence,
    ProviderQuotaReset: ::ProviderQuotaReset,
    ProviderSession: ::ProviderSession,
    CodexAccountScope: ::CodexAccountScope,
    ValidatesAgentProvider: ::ValidatesAgentProvider,
    RebaseAttemptGuard: ::RebaseAttemptGuard,
    PlatformIdentityRecord: ::PlatformIdentity,
    PlatformConfigBase: ::PlatformIdentity::PlatformConfig::Base,
    AdversarialReviewPrompt: ::Prompts::AdversarialReview,
    ChatProviderOptions: ::ChatProviderOptions,
    AgentProviderCatalogOptions: ::AgentProviderCatalogOptions
  }.freeze

  def api_for(name) = Syrus::Host.apis.find { |entry| entry.name == "Syrus::Host::#{name}" }

  ALIASED_AGENT_RUNTIME.each do |name, core|
    it "aliases Syrus::Host::#{name} to its core value and declares a public contract" do
      expect(Syrus::Host.const_get(name)).to equal(core)
      expect(Syrus::Host.public?("Syrus::Host::#{name}")).to be(true)
    end

    it "only lists members that exist on Syrus::Host::#{name}" do
      api_for(name).members.each do |member|
        exists = if member.match?(/\A[A-Z]/)
          core.const_defined?(member)
        else
          core.respond_to?(member) || core.method_defined?(member) || core.private_method_defined?(member) ||
            (core.respond_to?(:column_names) && core.column_names.any?)
        end
        expect(exists).to be_truthy, "#{name}.#{member}"
      end
    end
  end

  it "lists every agent role the plugins use and keeps them identical to core" do
    members = api_for(:AgentRole).members
    expect(members).to include("CHAT_PLANNER", "CHAT_CODING", "CHAT_LOCAL", "CHAT_ROLES", "WORKFLOW_IMPLEMENT",
      "WORKFLOW_ADVERSARIAL_REVIEWER", "WORKFLOW_VISUAL_REVIEWER", "WORKFLOW_ROLES", "AGENT_INSIGHT")
    members.each { |role| expect(Syrus::Host::AgentRole.const_get(role)).to equal(AgentRole.const_get(role)) }
  end

  it "keeps the provider outcome classes' outcomes available through the facade" do
    expect(Syrus::Host::ProviderUsageLimit::OUTCOME).to eq("provider_usage_limit")
    expect(Syrus::Host::ProviderAuthFailure::OUTCOME).to eq(ProviderAuthFailure::OUTCOME)
    expect(Syrus::Host::ProviderModelUnsupported::OUTCOME).to eq(ProviderModelUnsupported::OUTCOME)
  end

  describe Syrus::Host::AgentRuntime do
    it "exposes the chat workload policy for the current setting" do
      AppSetting.current.update!(contained_chat_execution: "off")
      expect(described_class.chat_workload_policy).to be_nil

      AppSetting.current.update!(contained_chat_execution: "required")
      expect(described_class.chat_workload_policy).to be_chat_agent.and be_fail_closed
    end

    it "terminates only live chat agents pinned to the revoked digest" do
      user = Factories.user
      chat = ChatSession.create!(user:)
      affected = SpawnedProcess.create!(kind: "agent", command: "agent", hostname: "worker", pid: 101,
        started_at: Time.current, chat_session: chat,
        resource_attribution: { "runtime_image_digest" => "sha256:affected" })
      unaffected = SpawnedProcess.create!(kind: "agent", command: "agent", hostname: "worker", pid: 102,
        started_at: Time.current, chat_session: chat,
        resource_attribution: { "runtime_image_digest" => "sha256:other" })
      allow(OperationalLogging).to receive(:ingest)

      expect(described_class.terminate_chat_processes(chat_session_ids: [ chat.id ],
        reason: "severe revocation", runtime_image_digest: "sha256:affected")).to eq(1)

      expect(affected.reload.kill_requested_at).to be_present
      expect(unaffected.reload.kill_requested_at).to be_nil
    end

    it "requires a digest so omission cannot broaden process termination" do
      expect {
        described_class.terminate_chat_processes(chat_session_ids: [ 1 ], reason: "severe revocation",
                                                  runtime_image_digest: nil)
      }.to raise_error(ArgumentError)
    end
  end

  describe Syrus::Host::AgentPrompts do
    it "delegates memory context to the core prompt and returns a string" do
      user = Factories.user
      repository = Factories.repository(user:)
      allow(Syrus::Memory).to receive(:prompt_context).and_call_original
      allow(Syrus::Memory).to receive(:prompt_context)
        .with(hash_including(user:, repository_ids: [ repository.id ])).and_return("remembered")

      expect(described_class.memory_context(user:, repository_ids: [ repository.id ])).to eq("remembered")
    end

    it "delegates the chat system prompt" do
      user = Factories.user
      repository = Factories.repository(user:)
      chat_session = ChatSession.create!(user:, repository:)
      freeze_time do
        expected = Prompts::ChatSystem.new(repository:, chat_session:).to_s
        expect(described_class.chat_system(repository:, chat_session:)).to eq(expected)
      end
    end

    it "returns the shared safety and summary instructions" do
      expect(described_class.git_safety_text).to equal(Prompts::GitSafety::TEXT)
      expect(described_class.submit_summary_instructions_text).to equal(Prompts::SubmitSummaryInstructions::TEXT)
    end
  end

  describe Syrus::Host::SkillCatalog do
    it "exposes the skill name pattern" do
      expect(described_class.name_pattern).to equal(Skills::NAME_PATTERN)
    end

    it "resolves, validates and renders through the core skill loader" do
      user = Factories.user
      repository = Factories.repository(user:)
      markdown = <<~MARKDOWN
        ---
        name: demo
        description: Greet a reader.
        parameters:
          - key: reader
            type: string
            required: true
        ---
        Hello {{reader}}
      MARKDOWN
      stub_repository_content(repository, files: { ".syrus/skills/demo/SKILL.md" => markdown })

      resolution = described_class.resolve(repository:, name: "demo", user:)
      expect(resolution.source).to eq(:repo_override)
      expect { described_class.validate_arguments!(resolution, {}) }.to raise_error(Skills::ParameterSchema::ValidationError)
      args = { "reader" => "Sam" }
      described_class.validate_arguments!(resolution, args)
      expect(described_class.render(resolution, args).strip).to eq("Hello Sam")
    end

    it "names the resolution and argument errors callers rescue" do
      expect(described_class.resolution_errors).to include(
        Skills::NotFoundError, ArgumentError, Skills::SkillMarkdown::ParseError, Skills::ParameterSchema::ParseError
      )
      expect(described_class.argument_errors).to include(Skills::ParameterSchema::ValidationError)
    end
  end
end
