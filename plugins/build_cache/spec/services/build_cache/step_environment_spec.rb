require "rails_helper"

RSpec.describe BuildCache::StepEnvironment do
  let(:declared_keys) do
    Syrus::PluginRegistry.providers_for(:step_environment).flat_map(&:forwarded_env_keys)
  end

  it "forwards the sccache S3 credentials into step subprocesses" do
    expect(declared_keys).to include(
      "SCCACHE_BUCKET", "SCCACHE_ENDPOINT", "SCCACHE_REGION",
      "SCCACHE_S3_KEY_PREFIX", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"
    )
  end

  it "never forwards SCCACHE_BASEDIRS" do
    # Path normalization would let a gcov build cache-hit across workflows and
    # silently corrupt coverage output. See plugins/build_cache/docs/syrus_docs/sccache_build_cache.md.
    expect(declared_keys).not_to include("SCCACHE_BASEDIRS")
  end

  it "reaches step subprocesses through the prepare env forward list" do
    expect(Steps::Prepare.prep_env_forward).to include("SCCACHE_BUCKET")
  end

  it "leaves the base env intact when the plugin is disabled" do
    PluginRecord.find_or_create_by!(name: "build_cache").update!(enabled: false, disableable: true)

    forwarded = Steps::Prepare.prep_env_forward

    expect(forwarded).to include("PATH", "HOME")
    expect(forwarded).not_to include("SCCACHE_BUCKET")
  end

  describe ".extra_env" do
    let_it_be(:job) { Factories.job }
    let_it_be(:workflow) { job.workflows.first }
    let(:workflow_scope) { PrepareScope.for_workflow(workflow) }

    it "computes a per-scope SCCACHE_SERVER_PORT" do
      env = described_class.extra_env(scope: workflow_scope, workspace_path: Pathname.new("/tmp/ws"))

      expect(env["SCCACHE_SERVER_PORT"]).to eq(BuildCache::DaemonAddress.port_for(workflow_scope).to_s)
    end

    it "reaches Steps::Prepare.prep_extra_env" do
      extra = Steps::Prepare.prep_extra_env(scope: workflow_scope, workspace_path: Pathname.new("/tmp/ws"))

      expect(extra["SCCACHE_SERVER_PORT"]).to eq(BuildCache::DaemonAddress.port_for(workflow_scope).to_s)
    end

    it "reaches Steps::Prepare.prep_extra_env for a chat-session scope too" do
      chat_session = ChatSession.create!(user: job.user)
      chat_scope = PrepareScope.for_chat_session(chat_session, repository: job.repository)

      extra = Steps::Prepare.prep_extra_env(scope: chat_scope, workspace_path: Pathname.new("/tmp/ws"))

      expect(extra["SCCACHE_SERVER_PORT"]).to eq(BuildCache::DaemonAddress.port_for(chat_scope).to_s)
      expect(extra["SCCACHE_SERVER_PORT"]).not_to eq(BuildCache::DaemonAddress.port_for(workflow_scope).to_s)
    end

    it "is not computed when the plugin is disabled" do
      PluginRecord.find_or_create_by!(name: "build_cache").update!(enabled: false, disableable: true)

      extra = Steps::Prepare.prep_extra_env(scope: workflow_scope, workspace_path: Pathname.new("/tmp/ws"))

      expect(extra).not_to have_key("SCCACHE_SERVER_PORT")
    end
  end
end
