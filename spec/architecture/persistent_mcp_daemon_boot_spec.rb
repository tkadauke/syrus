require "open3"
require "rails_helper"

RSpec.describe "persistent MCP daemon worker boot" do
  subject(:initializer) { Rails.root.join("config/initializers/persistent_mcp_daemon.rb").read }

  it "prewarms the daemon before a worker accepts agent runs" do
    expect(initializer).to include('SyrusVersion.role == "worker"')
    expect(initializer).to include("Feature.persistent_mcp_sidecar_enabled?")
    expect(initializer).to include("PersistentMcpDaemon.ensure_started")
    expect(initializer).to include("daemon&.health_check")
  end

  # Regression: the prewarm runs in a to_prepare callback, before production
  # eager-loads the app, so it is the first code to autoload Step. A load
  # cycle there (Step::Kind autoloading Steps, which read Step::Kind.registry
  # before it existed) made every worker boot's prewarm fail. The first agent
  # Run on each worker then paid the whole lazy tool build inside its health
  # check, timed out, and fell back to a cold stdio sidecar that the agent CLI
  # gave up on. This runs in a fresh process because this suite has long since
  # loaded both constants.
  it "builds a healthy daemon from a to_prepare callback, before anything else loads Step" do
    script = <<~RUBY
      require "./config/application"
      Rails.application.config.to_prepare do
        health = PersistentMcpDaemon.new(require_feature: false).health_check
        puts health[:status] == "ok" ? "ok" : "prewarm failed: \#{health[:error]}"
      end
      Rails.application.initialize!
    RUBY

    stdout, stderr, status = Open3.capture3({ "RAILS_ENV" => "test" }, RbConfig.ruby, "-e", script,
                                            chdir: Rails.root.to_s)

    expect(status).to be_success, stderr
    expect(stdout.lines.map(&:strip)).to include("ok"), stdout
  end

  it "loads Step::Kind first without a load cycle through Steps" do
    script = <<~RUBY
      require "./config/application"
      Rails.application.config.to_prepare do
        Step::Kind.registry
        puts Step::Kind.recovery_handler_for("no_such_plugin_step").recovery_for(nil).equal?(Steps::Base::UNDECLARED)
      end
      Rails.application.initialize!
    RUBY

    stdout, stderr, status = Open3.capture3({ "RAILS_ENV" => "test" }, RbConfig.ruby, "-e", script,
                                            chdir: Rails.root.to_s)

    expect(status).to be_success, stderr
    expect(stdout.lines.map(&:strip)).to include("true"), stdout
  end
end
