require "rails_helper"

RSpec.describe Syrus::Host::PublicApis do
  around do |example|
    original_apis = Syrus::Host.apis.dup
    example.run
  ensure
    described_class.install!
    Syrus::Host.apis.replace(original_apis)
  end

  # Regression: a code reload (a developer saving a file, or db:prepare
  # seeding after migrations) ran plugin to_prepare hooks before the host
  # reinstalled its aliases, so a plugin registering a relay handler got the
  # unloaded HandlerRegistry and crashed on its first constant lookup.
  it "drops its aliases before a reload unloads their classes, so plugins resolve the fresh class" do
    described_class.install!
    expect(Syrus::Host.const_defined?(:RuntimeRelayHandlers, false)).to be(true)

    # Calling class_unload! directly bypasses the normal reloader lifecycle.
    # Release its exclusive lock so later requests can run on other threads.
    reloader = Rails.application.reloader.new
    begin
      reloader.class_unload! { }
    ensure
      reloader.release_unload_lock!
    end

    expect(Syrus::Host.const_defined?(:RuntimeRelayHandlers, false)).to be(false)
    expect(Syrus::Host::RuntimeRelayHandlers).to equal(RuntimeRelay::HandlerRegistry)
  end

  it "leaves missing constants unresolved until the boot-time alias catalog is available" do
    described_class.remove_aliases!
    hide_const("Syrus::Host::PublicApis")

    expect { Syrus::Host::RuntimeRelayHandlers }.to raise_error(NameError) do |error|
      expect(error.name).to eq(:RuntimeRelayHandlers)
    end
    expect(Syrus::Host.const_defined?(:PublicApis, false)).to be(false)
  end

  it "rebuilds aliases and contracts without duplicates on every prepare pass" do
    registered_names = Syrus::Host.apis.map(&:name).uniq
    2.times { described_class.install! }

    contracts = [
      described_class::ALIAS_CONTRACTS, described_class::DOMAIN_CONTRACTS,
      described_class::SERVICE_CONTRACTS, described_class::FACADE_CONTRACTS, described_class::STATIC_CONTRACTS
    ]
    names = Syrus::Host.apis.map(&:name)
    expect(names).to eq(names.uniq)
    expect(names).to match_array(registered_names)
    contracts.flat_map(&:keys).each do |name|
      expect(names).to include("Syrus::Host::#{name}")
    end
    expect(Syrus::Host::StoredUpload).to respond_to(:save_with_file)
    expect(Syrus::Host::RepositoryConfigIssue).to respond_to(:hold_schedule?)
    expect(Syrus::Host::Record).to equal(ApplicationRecord)
    expect(Syrus::Host::BackgroundJob).to equal(ApplicationJob)
    expect(Syrus::Host::PluginInvocation).to equal(Syrus::PluginInvocation)
    expect(Syrus::Host::CapabilityFamily).to equal(Syrus::Plugin::Family)
    expect(Syrus::Host::CapabilityDispatch).to equal(Syrus::Plugin::Dispatch)
    expect(Syrus::Host::BackupArtifactSource).to equal(Syrus::Plugin::BackupArtifactSource)
    expect(Syrus::Host::BackupDestination).to equal(Syrus::Plugin::BackupDestination)
    expect(Syrus::Host::SystemAlertProvider).to equal(Syrus::Plugin::SystemAlertProvider)
    expect(Syrus::Host::PendingActionApiInvocation).to equal(PendingActions::ApiInvocation)
    expect(Syrus::Host::ExternalReviewer).to equal(Syrus::Plugin::ExternalReviewer)
    expect(Syrus::Host::ExternalReviewContext).to equal(Syrus::Plugin::ExternalReviewContext)
    expect(Syrus::Host::Toolkit).to equal(Syrus::Plugin::Toolkit)
    expect(Syrus::Host::Steps).to respond_to(:where, :joins)
  end

  it "declares the host methods used for database profile discovery and listing audits" do
    apis = Syrus::Host.apis.index_by(&:name)
    expect(apis.fetch("Syrus::Host::DatabaseProfiles").members).to include("configured?", "connections", "save_postgresql!", "delete_postgresql!")
    expect(apis.fetch("Syrus::Host::MysqlQueryAudit").members).to include("create!", "record_listing!")
    expect(Syrus::Host::DatabaseProfiles).to respond_to(:configured?, :connections)
    expect(Syrus::Host::MysqlQueryAudit).to respond_to(:create!, :record_listing!)
  end

  it "reads agent-runtime defaults from core without exposing the invocation engine" do
    runtime = Syrus::Host::AgentRuntime

    expect(runtime.default_timeout_seconds).to eq(AgentInvocation::DEFAULT_TIMEOUT_SECONDS)
    expect(runtime.silent_timeout_seconds).to eq(AgentInvocation::SILENT_TIMEOUT_SECONDS)
    expect(runtime.default_max_turns).to eq(AgentInvocation::DEFAULT_MAX_TURNS)
    expect(runtime.max_event_bytes).to eq(AgentInvocation::MAX_EVENT_BYTES)
    expect(runtime.forwarded_env_keys).to equal(AgentInvocation::ENV_FORWARD)
    expect { runtime.oversized_event_handler("Test").call(10) }.not_to raise_error
    expect(Syrus::Host::InvocationResult).to equal(AgentInvocation::Result)
    expect(Syrus::Host.public?("Syrus::Host::AgentRuntime")).to be(true)
  end

  it "backs every member of the agent-provider facades the agent plugins use" do
    {
      AgentRuntime: Syrus::Host::AgentRuntime, ProcessRunner: ProcessRunner, PerformanceLogging: PerformanceLogging,
      WorkflowWorkspace: WorkflowWorkspace, McpTools: Mcp::Tools, ToolContext: McpToolContext, Record: ApplicationRecord
    }.each do |name, target|
      api = Syrus::Host.apis.find { |entry| entry.name == "Syrus::Host::#{name}" }
      members = api.members.reject { |member| member.match?(/\A[A-Z]/) }
      singleton_members = members.select { |member| target.respond_to?(member) }
      expected = %w[agent_mounts report_duration data_root agent_home_for utf8 write_log from_server_context transaction default_timeout_seconds] & members
      expect(singleton_members).to include(*expected), name.to_s if expected.any?
    end
  end

  it "aliases the source, execution, and speech-to-text contracts onto their core values" do
    {
      ExecutionBackend: Syrus::Plugin::ExecutionBackend, InputSource: Syrus::Plugin::InputSource,
      SourceControlProvider: Syrus::Plugin::SourceControlProvider, SpeechToTextProvider: Syrus::Plugin::SpeechToTextProvider,
      PlatformDelivery: Syrus::Plugin::PlatformDelivery, PurgeContributor: Syrus::Plugin::PurgeContributor,
      WorkerCapabilityProbe: Syrus::Plugin::WorkerCapabilityProbe,
      WorkflowArtifactContributor: Syrus::Plugin::WorkflowArtifactContributor,
      WorkspaceGitTransport: Syrus::Plugin::WorkspaceGitTransport, AgenticConnection: Syrus::Plugin::AgenticConnection,
      GatedToolSet: Syrus::Plugin::GatedToolSet, ContentSource: RepositoryContent::Source,
      ContentRevision: RepositoryContent::Revision, ContentEntry: RepositoryContent::Entry,
      ContentBlob: RepositoryContent::Blob, ContentChange: RepositoryContent::Change, ContentRef: RepositoryContent::Ref,
      ContentCommit: RepositoryContent::Commit, ContentCommitHistory: RepositoryContent::CommitHistory,
      ContentDivergence: RepositoryContent::Divergence, ContentError: RepositoryContent::Error,
      ContentNotFound: RepositoryContent::NotFound, ContentUnavailable: RepositoryContent::Unavailable,
      ContentUnknownRevision: RepositoryContent::UnknownRevision, ContentUnsupported: RepositoryContent::Unsupported,
      ContentTooLarge: RepositoryContent::TooLarge, ContentTruncated: RepositoryContent::Truncated,
      ExecutionBackendBase: Execution::Backend, LocalExecution: Execution::Local,
      SpeechToTextBase: ChatSpeechToText::Providers::Base, SpeechToTextError: ChatSpeechToText::Providers::TranscriptionError,
      SpeechToTextResult: ChatSpeechToText::Providers::TranscriptionResult,
      SpeechToTextInvalidAudio: ChatSpeechToText::Providers::InvalidAudio,
      SpeechToTextStreamingDelta: ChatSpeechToText::Providers::StreamingDelta,
      SpeechToTextTimeout: ChatSpeechToText::Providers::TranscriptionTimeout,
      SpeechToTextUnavailable: ChatSpeechToText::Providers::TranscriptionUnavailable,
      SpeechToTextTelemetry: ChatSpeechToText::Telemetry
    }.each do |name, core|
      expect(Syrus::Host.const_get(name)).to equal(core), name.to_s
      expect(Syrus::Host.public?("Syrus::Host::#{name}")).to be(true), name.to_s
    end
  end

  it "backs every listed member of the value and telemetry facades with the core class" do
    {
      ContentBlob: %i[path bytes size truncated content_id], ContentEntry: %i[path type size content_id],
      ContentRevision: %i[id ref observed_at], ContentCommit: %i[sha message authored_at],
      ContentDivergence: %i[ahead behind]
    }.each do |name, members|
      api = Syrus::Host.apis.find { |entry| entry.name == "Syrus::Host::#{name}" }
      expect(api.members).to include(*members.map(&:to_s)), name.to_s
      expect(Syrus::Host.const_get(name).members).to include(*members), name.to_s
    end
    telemetry = Syrus::Host::SpeechToTextTelemetry
    Syrus::Host.apis.find { |entry| entry.name == "Syrus::Host::SpeechToTextTelemetry" }.members.each do |member|
      expect(telemetry).to respond_to(member)
    end
  end

  it "lists the extra McpTools and ProcessRunner members the source and infrastructure plugins call" do
    mcp = Syrus::Host.apis.find { |entry| entry.name == "Syrus::Host::McpTools" }.members
    runner = Syrus::Host.apis.find { |entry| entry.name == "Syrus::Host::ProcessRunner" }.members

    expect(mcp).to include("unauthorized", "truncate_text")
    expect(runner).to include("probe_mounts")
    expect(Mcp::Tools).to respond_to(:unauthorized, :truncate_text)
    expect(ProcessRunner).to respond_to(:probe_mounts)
  end

  it "queues chat title generation without exposing the job to plugins" do
    expect {
      Syrus::Host::ChatTitles.enqueue(chat_id: 12, message_id: 34)
    }.to have_enqueued_job(ChatTitleJob).with(12, 34)
  end

  it "reads disk usage without exposing the core service" do
    Dir.mktmpdir do |path|
      snapshot = Syrus::Host::DiskUsage.read(path)
      expect(snapshot).to have_attributes(path:, total_bytes: be_positive, available_bytes: be >= 0)
    end
  end

  it "builds system alerts without exposing the core value class" do
    alert = Syrus::Host::SystemAlert.build(
      id: "plugin:warning", severity: :warn, title: "Warning", message: "Details", action_steps: [ "Inspect it." ]
    )

    expect(alert).to be_a(SystemAlerts::Alert)
    expect(alert.id).to eq("plugin:warning")
  end

  it "requires admin page providers to implement their declared metadata" do
    provider = Class.new { include Syrus::Host::AdminPage }

    expect { provider.admin_pages }.to raise_error(NotImplementedError)
  end

  it "resolves alias targets again instead of retaining an earlier class generation" do
    replacement = Class.new
    stub_const("ApplicationRecord", replacement)

    described_class.install!

    expect(Syrus::Host::Record).to equal(replacement)
  end

  it "does not discard contracts managed by another host API declaration" do
    external = Syrus::Host.api(
      "Syrus::Host::ExternalExample",
      since: "1.2.3",
      summary: "An independently managed contract.",
      members: []
    )

    described_class.install!

    expect(Syrus::Host.apis).to include(external)
  end

  it "keeps each reloadable domain facade in its Zeitwerk-matching file" do
    described_class::DOMAIN_CONTRACTS.each_key do |name|
      path = Rails.root.join("app/models/syrus/host/#{name.to_s.underscore}.rb")

      expect(path).to exist
      expect("Syrus::Host::#{name}".constantize.record_class).to equal(name.to_s.constantize)
    end
  end
end
