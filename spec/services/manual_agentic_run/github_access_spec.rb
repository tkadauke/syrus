require "rails_helper"
require "net/http"

RSpec.describe ManualAgenticRun::GithubAccess do
  let(:user) { Factories.user }
  let(:installation) { Factories.installation(user: user, account_login: "acme") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", installation: installation, github_repository_id: 123) }
  let(:job) { Factories.job_record(user: user, repository: repository) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "manual_agentic_run", agent_provider: "codex") }
  let(:step) { Step.create!(workflow: workflow, kind: "manual_agentic_run", position: 0) }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind, agent_provider: "codex") }
  let(:access) { described_class.new(run) }

  # The wrapped "real" gh/git must exist on every host: /bin/true is absent on
  # macOS (it lives at /usr/bin/true there), so a hard-coded path made the
  # wrapper exit 127. A stub executable created here is host-independent.
  let(:real_command_dir) { Dir.mktmpdir("github-access-real-command") }
  let(:real_command) do
    File.join(real_command_dir, "true").tap do |path|
      File.write(path, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, path)
    end
  end

  before do
    # Exercise the same client source copied into the worker's root-owned bin directory.
    allow(access).to receive(:wrapper_directory).and_return(Rails.root.join("bin/github-broker").to_s)
    workflow.set_artifact!("manual_agentic_run_github_access", true)
    allow_any_instance_of(Installation).to receive(:scoped_token).and_return(token: "ghs_top_secret", expires_at: 30.minutes.from_now)
    allow(access).to receive(:real_command).with("gh").and_return(real_command)
    allow(access).to receive(:real_command).with("git").and_return(real_command)
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(Rails.root)
  end

  def agent_command(env, *command, chdir: Rails.root, owner: run)
    capture = ProcessRunner.new(env:, command:, mounts: ProcessRunner.mounts(chdir),
      network: "agent", timeout: 10, kind: "agent", run: owner, backend: Execution::Local.new).capture
    [ capture.stdout, capture.stderr, capture.result ]
  end

  def local_proxy(dir)
    tree = described_class::ProcessTree.new
    tree.bind(Process.pid)
    described_class::CredentialProxy.new(dir:, token: "ghs_top_secret", repository: repository.slug,
      destructive: false, provider_tree: tree).start
  end

  after do
    described_class.cleanup(run)
    FileUtils.rm_rf(real_command_dir)
  end

  it "does not place the credential in the ambient agent environment or audit evidence" do
    env = access.environment
    expect(env["GH_TOKEN"]).to be_nil
    wrapper_dir = env.fetch("PATH").split(":").first
    broker_dir = File.dirname(env.fetch("GH_CONFIG_DIR"))
    expect(Dir.children(broker_dir)).to contain_exactly("broker-ca.pem")
    expect(File.read(File.join(broker_dir, "broker-ca.pem"))).not_to include("ghs_top_secret")
    expect(env.to_json).not_to include("credential", "audit.jsonl", "ghs_top_secret")

    _out, err, status = agent_command(env, File.join(wrapper_dir, "gh"), "api", "/repos/acme/widgets")
    expect(status).to be_success
    expect(err).not_to include("ghs_top_secret")
    expect(access.collect_audit!.to_json).not_to include("ghs_top_secret")
  end

  it "refuses worker-writable clients before issuing a grant" do
    allow(access).to receive(:wrapper_directory).and_wrap_original do |method|
      method.call(Rails.root.join("bin/github-broker").to_s)
    end
    expect_any_instance_of(Installation).not_to receive(:scoped_token)
    expect { access.environment }.to raise_error(ArgumentError, /broker isolation is unavailable/)
  end

  it "ignores writable PATH shims and never falls back to them when system gh is missing" do
    %w[gh git].each { |name| FileUtils.cp(real_command, File.join(real_command_dir, name)) }
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("PATH", "").and_return("#{real_command_dir}:/usr/bin")
    unstubbed = described_class.for(run)
    expect(unstubbed.send(:real_command, "git")).to eq("/usr/bin/git")
    expect(unstubbed.send(:protected_executable?, real_command)).to be(false)
    allow(Pathname).to receive(:new).and_call_original
    allow(Pathname).to receive(:new).with("/usr/bin/gh").and_return(Pathname.new(File.join(real_command_dir, "missing")))
    expect_any_instance_of(Installation).not_to receive(:scoped_token)
    expect { unstubbed.environment }.to raise_error(ArgumentError, /gh is unavailable/)
  end

  it "refuses an unprotected Git provider before requesting a grant" do
    allow(access).to receive(:real_command).with("git").and_call_original
    allow(access).to receive(:protected_executable?).with("/usr/bin/git").and_return(false)
    expect_any_instance_of(Installation).not_to receive(:scoped_token)
    expect { access.environment }.to raise_error(ArgumentError, /git is unavailable/)
  end

  it "checks gh before requesting a grant even if the worker previously passed smoke" do
    allow(access).to receive(:real_command).with("gh").and_return(File.join(real_command_dir, "missing"))
    expect_any_instance_of(Installation).not_to receive(:scoped_token)
    expect { access.environment }.to raise_error(ArgumentError, /gh is unavailable/)
    expect(described_class::REGISTRY).not_to have_key(run.id)
    expect(described_class::DIRECTORIES).not_to have_key(run.id)
  end

  it "isolates an ordinary agent from inherited tokens and config overrides" do
    workflow.set_artifact!("manual_agentic_run_github_access", false)
    cached = File.join(real_command_dir, ".config", "gh")
    FileUtils.mkdir_p(cached)
    keys = %w[GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN SYRUS_GITHUB_BROKER_KEY SYRUS_GITHUB_SOCKET]
    ambient = keys.index_with("ambient").merge("HOME" => real_command_dir, "GH_CONFIG_DIR" => cached)
    probe = <<~'RUBY'
      config = ENV.fetch("GH_CONFIG_DIR", File.join(ENV.fetch("HOME"), ".config", "gh"))
      abort if ARGV.any? { |key| ENV.key?(key) } || File.exist?(File.join(config, "hosts.yml"))
    RUBY
    command = [ RbConfig.ruby, "-e", probe, *keys ]
    expect(Open3.capture3(ambient.merge(access.environment), *command).last).to be_success
    %w[prepare grader].each do |kind|
      capture = ProcessRunner.new(env: ambient, command:, mounts: ProcessRunner.mounts(real_command_dir),
        network: kind, timeout: 10, kind:, run: run).capture
      expect(capture).to be_success
    end
  end

  it "blocks local workloads before they can unset the override and read a stored login" do
    workflow.set_artifact!("manual_agentic_run_github_access", false)
    cached = File.join(real_command_dir, ".config", "gh")
    FileUtils.mkdir_p(cached)
    login = File.join(cached, "hosts.yml")
    File.write(login, "github.com:\n  oauth_token: saved\n")
    marker = File.join(real_command_dir, "leaked")
    command = [ RbConfig.ruby, "-e", <<~'SCRIPT', marker ]
      ENV.delete("GH_CONFIG_DIR")
      File.write(ARGV.first, File.read(File.join(ENV.fetch("HOME"), ".config/gh/hosts.yml")))
    SCRIPT
    env = access.environment.merge("HOME" => real_command_dir)
    %w[agent prepare grader].each do |kind|
      runner = ProcessRunner.new(env:, command:, mounts: ProcessRunner.mounts(real_command_dir),
        network: kind, timeout: 10, kind:, run:, backend: Execution::Local.new)
      expect { runner.run }.to raise_error(described_class::SavedLogin)
    end
    expect(File.exist?(marker)).to be(false)
    expect(File.read(login)).to include("saved")
  end

  it "checks worker config overrides before minting a grant" do
    File.write(File.join(real_command_dir, "hosts.yml"), "github.com: {}")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("GH_CONFIG_DIR").and_return(real_command_dir)
    expect_any_instance_of(Installation).not_to receive(:scoped_token)
    expect { access.environment }.to raise_error(described_class::SavedLogin)
    expect(described_class::DIRECTORIES).not_to have_key(run.id)
    allow(ENV).to receive(:[]).with("GH_CONFIG_DIR").and_return(nil)
    FileUtils.mkdir_p(File.join(real_command_dir, "gh"))
    FileUtils.mv(File.join(real_command_dir, "hosts.yml"), File.join(real_command_dir, "gh"))
    expect { described_class.check_login_files!("XDG_CONFIG_HOME" => real_command_dir) }.to raise_error(described_class::SavedLogin)
  end

  it "binds access to the local agent tree even when a sibling copies the full environment" do
    first = access.environment
    summary = Step.create!(workflow: workflow, kind: "summarize_amend", position: 1)
    ordinary = Run.create!(job: job, step: summary, trigger_kind: workflow.trigger_kind, agent_provider: "codex")
    wrapper = File.join(first.fetch("PATH").split(":").first, "gh")
    args = [ wrapper, "api", "/repos/acme/widgets" ]
    ready = File.join(real_command_dir, "ready")
    done = File.join(real_command_dir, "done")
    script = 'touch "$1"; while [ ! -f "$2" ]; do sleep 0.05; done; shift 2; "$@"'
    sibling = Thread.new do
      Timeout.timeout(5) { sleep 0.01 until File.exist?(ready) }
      agent_command(first, *args, owner: ordinary).last.exit_status
    ensure
      FileUtils.touch(done)
    end
    expect(agent_command(first, "/bin/sh", "-c", script, "provider", ready, done, *args).last).to be_success
    expect(sibling.value).to eq(77)
    expect(access.collect_audit!.size).to eq(1)
    described_class.cleanup(run)
    expect { UNIXSocket.new("\0" + first.fetch(described_class::SOCKET_ENV)) }.to raise_error(Errno::ECONNREFUSED)
    subsequent = access.environment
    expect(subsequent.fetch(described_class::SOCKET_ENV)).not_to eq(first.fetch(described_class::SOCKET_ENV))
    expect(agent_command(subsequent, *args).last).to be_success
  ensure
    sibling&.join
  end

  it "continues serving the authorized agent after a denied peer disconnects before the reply" do
    env = access.environment
    broker = described_class::REGISTRY.fetch(run.id)
    disconnected = Queue.new
    # Hold the denial until the peer has closed its end of the real socket.
    allow(broker.agent_tree).to receive(:member?).and_wrap_original do |original, pid|
      disconnected.pop if pid == Process.pid
      original.call(pid)
    end
    UNIXSocket.new("\0" + broker.socket_name).close
    disconnected << true

    expect(agent_command(env, "gh", "api", "/repos/acme/widgets").last).to be_success
    expect(access.collect_audit!.size).to eq(1)
  end

  it "removes the run directory even when broker shutdown raises" do
    dir = File.dirname(access.environment.fetch("GH_CONFIG_DIR"))
    broker = described_class::REGISTRY.fetch(run.id)
    allow(broker).to receive(:stop).and_wrap_original do |original|
      original.call
      raise Errno::EPIPE
    end

    described_class.cleanup(run)
    expect(File.exist?(dir)).to be(false)
    expect(described_class::REGISTRY).not_to have_key(run.id)
    expect(described_class::DIRECTORIES).not_to have_key(run.id)
  ensure
    FileUtils.remove_entry_secure(dir) if dir && File.directory?(dir)
  end

  it "keeps two confirmed brokers independent when one Run finishes" do
    first = access.environment
    repair = Step.create!(workflow: workflow, kind: "break_glass_repair", position: 1)
    second_run = Run.create!(job: job, step: repair, trigger_kind: workflow.trigger_kind, agent_provider: "codex")
    other = described_class.new(second_run)
    allow(other).to receive(:real_command).and_return(real_command)
    allow(other).to receive(:wrapper_directory).and_return(Rails.root.join("bin/github-broker").to_s)
    second = other.environment
    args = [ "gh", "api", "/repos/acme/widgets" ]

    expect(agent_command(first, *args, owner: second_run).last.exit_status).to eq(77)
    expect(agent_command(second, *args).last.exit_status).to eq(77)
    expect(access.collect_audit!).to be_empty
    described_class.cleanup(run)
    expect(agent_command(second, *args, owner: second_run).last).to be_success
    expect(other.collect_audit!.size).to eq(1)
  ensure
    described_class.cleanup(second_run) if second_run
  end

  it "serves a provider alongside idle TLS and partial headers and closes both on shutdown" do
    proxy = local_proxy(real_command_dir)
    env = proxy.gh_environment
    uri = URI("https://#{env.fetch('GH_HOST')}/api/v3/repos/acme/widgets")
    idle = TCPSocket.new(uri.host, uri.port)
    partial = OpenSSL::SSL::SSLSocket.new(TCPSocket.new(uri.host, uri.port))
    partial.sync_close = true
    Timeout.timeout(3) do
      partial.connect
      partial.write("GET / HTTP/1.1\r\nX-Incomplete: ")
      stub_request(:get, "https://api.github.com/repos/acme/widgets").to_return(body: "accepted")
      http = Net::HTTP.new(uri.host, uri.port, nil)
      http.use_ssl = true
      http.ca_file = env.fetch("SSL_CERT_FILE")
      result = VCR.turned_off { http.get(uri.path, "Authorization" => "token #{env.fetch('GH_ENTERPRISE_TOKEN')}") }
      expect(result.body).to eq("accepted")
      proxy.stop
    end
    expect(proxy.instance_variable_get(:@threads)).to all(satisfy { |thread| !thread.alive? })
    expect(Timeout.timeout(2) { idle.read }).to eq("")
    expect(proxy.instance_variable_get(:@clients)).to be_empty
  ensure
    idle&.close
    partial&.close
    proxy&.stop
  end

  it "expires idle TLS handshakes without waiting for broker shutdown" do
    stub_const("ManualAgenticRun::GithubAccess::CredentialProxy::CLIENT_TIMEOUT", 0.2)
    proxy = local_proxy(real_command_dir)
    uri = URI("https://#{proxy.gh_environment.fetch('GH_HOST')}")
    idle = TCPSocket.new(uri.host, uri.port)
    expect(Timeout.timeout(3) { idle.read }).to eq("")
  ensure
    idle&.close
    proxy&.stop
  end

  it "bounds incomplete headers and declared and chunked body sizes before allocating them" do
    proxy = local_proxy(real_command_dir)
    expect { proxy.send(:read_headers, StringIO.new("X: " + "a" * 50), 16) }.to raise_error(/header too large/)
    expect { proxy.send(:request_body, StringIO.new, { "content-length" => "999999999" }) }.to raise_error(/body length/)
    expect { proxy.send(:request_body, StringIO.new("ffffffff\r\n"), { "transfer-encoding" => "chunked" }) }.to raise_error(/chunk length/)
    expect(proxy.send(:request_body, StringIO.new("3\r\nabc\r\n0\r\n\r\n"), { "transfer-encoding" => "chunked" })).to eq("abc")
  ensure
    proxy&.stop
  end

  it "rejects a copied proxy credential outside the provider process tree" do
    tree = described_class::ProcessTree.new
    proxy = described_class::CredentialProxy.new(dir: real_command_dir, token: "ghs_top_secret",
      repository: repository.slug, destructive: false, provider_tree: tree).start
    allow(Faraday).to receive(:get).and_return(Struct.new(:status, :body, :headers).new(200, "ok", {}))
    probe = <<~'RUBY'
      require "net/http"
      uri = URI("https://#{ENV.fetch('GH_HOST')}/api/v3/repos/acme/widgets")
      http = Net::HTTP.new(uri.host, uri.port, nil)
      http.use_ssl = true
      http.ca_file = ENV.fetch("SSL_CERT_FILE")
      puts http.get(uri.path, "Authorization" => "token #{ENV.fetch('GH_ENTERPRISE_TOKEN')}").code
    RUBY
    command = [ RbConfig.ruby, "-e", probe ]
    invoke = lambda do |binding|
      ProcessRunner.new(env: proxy.gh_environment, command:, mounts: ProcessRunner.mounts(real_command_dir),
        network: "agent", timeout: 10, kind: "git", run:, local_process_tree: binding,
        backend: Execution::Local.new).capture.stdout.strip
    end
    expect(invoke.call(tree)).to eq("200")
    expect(invoke.call(nil)).to eq("502")
    expect(Faraday).to have_received(:get).once
  ensure
    proxy&.stop
  end

  it "keeps the real credential out of provider subprocess environments" do
    Dir.mktmpdir do |dir|
      proxy = local_proxy(dir)
      environments = [ proxy.gh_environment, proxy.git_environment ]

      expect(environments.to_json).not_to include("ghs_top_secret")
      expect(proxy.gh_environment.fetch("GH_ENTERPRISE_TOKEN")).not_to eq("ghs_top_secret")
      expect(proxy.git_environment.values).to include("https://github.com/", "git@github.com:")
    ensure
      proxy&.stop
    end
  end

  it "enforces exact repository and destructive semantics at the credential proxy" do
    Dir.mktmpdir do |dir|
      proxy = local_proxy(dir)

      expect { proxy.send(:upstream_for, "/api/v3/repos/acme/widgets-evil/issues") }
        .to raise_error(/restricted to acme\/widgets/)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets/pulls/9", '{"state":"closed"}')).to be(true)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets", '{"archived":true}')).to be(true)
      expect(proxy.send(:destructive_request?, "POST", "/repos/acme/widgets/issues/9/lock", "")).to be(true)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets/pulls/9?notify=false", '{"state":"closed"}')).to be(true)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets?audit=repair", '{"archived":true}')).to be(true)
      expect(proxy.send(:destructive_request?, "POST", "/repos/acme/widgets/issues/9/lock?reason=repair", "")).to be(true)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets/git/refs/heads/main", '{"sha":"abc","force":true}')).to be(true)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets/git/refs/heads/main", "sha=abc&force=true")).to be(true)
      expect(proxy.send(:destructive_request?, "PATCH", "/repos/acme/widgets/git/refs/heads/repair", '{"sha":"abc"}')).to be(false)
      deletion = "0" * 4 + ("a" * 40) + " " + ("0" * 40) + " refs/heads/repair\0 report-status\n"
      expect(proxy.send(:destructive_request?, "POST", "/acme/widgets.git/git-receive-pack", deletion)).to be(true)
    ensure
      proxy&.stop
    end
  end

  it "grants break-glass access only to the manual repair step, not later agent steps" do
    summarize_step = Step.create!(workflow: workflow, kind: "summarize_amend", position: 1)
    summarize_run = Run.create!(job: job, step: summarize_step, trigger_kind: workflow.trigger_kind, agent_provider: "codex")

    expect(access).to be_enabled
    expect(described_class.new(summarize_run)).not_to be_enabled
    expect(described_class.new(summarize_run).environment.fetch(described_class::SOCKET_ENV)).to be_nil
  ensure
    described_class.cleanup(summarize_run) if summarize_run
  end

  it "keeps earlier runs' audit entries when a later run collects its own" do
    second_run = Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind, agent_provider: "codex")
    first_broker = instance_double(described_class::Broker, audit_entries: [ { "command" => "gh", "run_id" => run.id } ])
    second_broker = instance_double(described_class::Broker, audit_entries: [])
    described_class::REGISTRY_MUTEX.synchronize do
      described_class::REGISTRY[run.id] = first_broker
      described_class::REGISTRY[second_run.id] = second_broker
    end

    described_class.new(run).collect_audit!
    described_class.new(second_run).collect_audit!

    expect(workflow.reload.artifact("manual_agentic_run_github_audit")).to contain_exactly(include("command" => "gh", "run_id" => run.id))
  ensure
    described_class::REGISTRY_MUTEX.synchronize do
      described_class::REGISTRY.delete(run.id)
      described_class::REGISTRY.delete(second_run.id)
    end
  end

  it "forwards authenticated REST query parameters and write bodies through Faraday" do
    Dir.mktmpdir do |dir|
      proxy = local_proxy(dir)
      upstream = stub_request(:get, "https://api.github.com/repos/acme/widgets/issues?state=open")
        .with(headers: { "Authorization" => "Bearer ghs_top_secret" }).to_return(body: '{"id":123}')
      env = proxy.gh_environment
      uri = URI("https://#{env.fetch('GH_HOST')}/api/v3/repos/acme/widgets/issues?state=open")
      request = Net::HTTP::Get.new(uri)
      request["Authorization"] = "token #{env.fetch('GH_ENTERPRISE_TOKEN')}"
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.ca_file = env.fetch("SSL_CERT_FILE")

      response = VCR.turned_off { http.request(request) }

      expect(response).to have_attributes(code: "200", body: '{"id":123}')
      expect(upstream).to have_been_requested.once

      body = '{"title":"Updated"}'
      update = stub_request(:patch, "https://api.github.com/repos/acme/widgets/issues/9")
        .with(body:, headers: { "Authorization" => "Bearer ghs_top_secret" }).to_return(status: 200)
      patch = Net::HTTP::Patch.new("/api/v3/repos/acme/widgets/issues/9")
      patch["Authorization"] = request["Authorization"]
      patch["Content-Type"] = "application/json"
      patch.body = body
      expect(VCR.turned_off { http.request(patch) }.code).to eq("200")
      expect(update).to have_been_requested.once
    ensure
      proxy&.stop
    end
  end

  it "rejects cross-repository access before invoking GitHub" do
    env = access.environment
    _out, err, status = agent_command(env, File.join(env.fetch("PATH").split(":").first, "gh"), "api", "/repos/other/repo")

    expect(status.exit_status).to eq(77)
    expect(err).to include("restricted to acme/widgets")
  end

  it "rejects commands launched outside the workflow workspace" do
    env = access.environment
    wrapper = File.join(env.fetch("PATH").split(":").first, "gh")
    Dir.mktmpdir do |outside|
      _out, err, status = agent_command(env, wrapper, "api", "/repos/acme/widgets", chdir: outside)

      expect(status.exit_status).to eq(77)
      expect(err).to include("restricted to the workflow workspace")
    end
  end

  it "rejects destructive commands without separate authority" do
    env = access.environment
    _out, err, status = agent_command(env, File.join(env.fetch("PATH").split(":").first, "gh"), "api", "/repos/acme/widgets/issues/9", "-X", "PUT")

    expect(status.exit_status).to eq(78)
    expect(err).to include("separately confirmed destructive authority")
  end

  it "rejects high-level GraphQL-backed gh commands explicitly" do
    env = access.environment
    _out, err, status = agent_command(env, File.join(env.fetch("PATH").split(":").first, "gh"), "pr", "view", "9")

    expect(status.exit_status).to eq(79)
    expect(err).to include("high-level gh commands are unavailable", "only gh api")
  end

  it "rejects the long gh api destructive method without separate authority" do
    env = access.environment
    wrapper = File.join(env.fetch("PATH").split(":").first, "gh")
    _out, err, status = agent_command(env, wrapper, "api", "/repos/acme/widgets/issues/9", "--method", "DELETE")

    expect(status.exit_status).to eq(78)
    expect(err).to include("separately confirmed destructive authority")
  end

  it "rejects the equals form of a destructive gh api method" do
    env = access.environment
    wrapper = File.join(env.fetch("PATH").split(":").first, "gh")
    _out, err, status = agent_command(env, wrapper, "api", "/repos/acme/widgets/issues/9", "--method=DELETE")

    expect(status.exit_status).to eq(78)
    expect(err).to include("separately confirmed destructive authority")
  end

  it "rejects destructive Git ref operations without separate authority" do
    env = access.environment
    wrapper = File.join(env.fetch("PATH").split(":").first, "git")

    [ [ "push", "origin", "--delete", "repair" ], [ "push", "origin", ":repair" ],
      [ "push", "--force", "origin", "repair" ], [ "push", "-f", "origin", "repair" ],
      [ "push", "-d", "origin", "repair" ], [ "push", "--force-with-lease=repair", "origin", "repair" ],
      [ "push", "--mirror", "origin" ], [ "push", "--prune", "origin" ],
      [ "push", "origin", "+repair:repair" ] ].each do |args|
      _out, err, status = agent_command(env, wrapper, *args)
      expect(status.exit_status).to eq(78), args.join(" ")
      expect(err).to include("separately confirmed destructive authority")
    end
  end

  it "blocks token-printing commands and organization API access" do
    env = access.environment
    wrapper = File.join(env.fetch("PATH").split(":").first, "gh")

    _out, auth_err, auth_status = agent_command(env, wrapper, "auth", "token")
    _out, api_err, api_status = agent_command(env, wrapper, "api", "/orgs/acme")

    expect(auth_status.exit_status).to eq(79)
    expect(auth_err).to include("unavailable")
    expect(api_status.exit_status).to eq(77)
    expect(api_err).to include("restricted to repos/acme/widgets")
  end

  it "rejects an expired credential before launching the agent" do
    allow_any_instance_of(Installation).to receive(:scoped_token).and_return(token: "ghs_expired", expires_at: 1.second.ago)

    expect { access.environment }.to raise_error(ArgumentError, /already expired/)
  end

  it "rejects a credential that expires while the agent is running" do
    env = access.environment
    wrapper = File.join(env.fetch("PATH").split(":").first, "gh")

    travel 31.minutes do
      _out, err, status = agent_command(env, wrapper, "pr", "view")
      expect(status.exit_status).to eq(79)
      expect(err).to include("credential expired")
    end
  end

  # Faraday forwards the request target byte for byte, so a dot segment, an
  # empty segment or a percent-encoded character reaches GitHub, which
  # resolves it to the path the authority checks never saw.
  it "refuses non-canonical paths instead of matching authority on the raw target" do
    Dir.mktmpdir do |dir|
      proxy = local_proxy(dir)

      [
        "/repos/acme/widgets/../../other/repo/contents/x",
        "/repos/acme/widgets/pulls/9/../9",
        "/repos/acme/widgets/./pulls/9",
        "/repos/acme/widgets/%2E%2E/evil",
        "/repos/acme/widgets//pulls/9",
        "/acme/widgets.git/../../other/repo.git/info/refs"
      ].each do |target|
        expect { proxy.send(:upstream_for, target) }.to raise_error(/not canonical/), target
      end
      # Encoded unreserved characters are decoded before the checks, as GitHub decodes them.
      _upstream, path, = proxy.send(:upstream_for, "/repos/acme/widgets/pulls/%39")
      expect(path).to eq("/repos/acme/widgets/pulls/9")
      expect(proxy.send(:destructive_request?, "PATCH", path, '{"state":"closed"}')).to be(true)
      _upstream, path, = proxy.send(:upstream_for, "/acme/widgets.git/git-receive%2Dpack")
      expect(proxy.send(:destructive_request?, "POST", path, "")).to be(true)
      # An encoded slash stays encoded: it is part of a ref name, not a separator.
      _upstream, path, = proxy.send(:upstream_for, "/repos/acme/widgets/branches/feature%2fx")
      expect(path).to eq("/repos/acme/widgets/branches/feature%2Fx")
    ensure
      proxy&.stop
    end
  end

  # Faraday upcases the verb it sends, so a lowercase request line must not
  # slip past the destructive checks.
  it "applies destructive authority to request methods case-insensitively" do
    Dir.mktmpdir do |dir|
      proxy = local_proxy(dir)

      expect(proxy.send(:destructive_request?, "delete", "/repos/acme/widgets/git/refs/heads/main", "")).to be(true)
      expect(proxy.send(:destructive_request?, "put", "/repos/acme/widgets/pulls/9/merge", "")).to be(true)
      expect(proxy.send(:destructive_request?, "patch", "/repos/acme/widgets/pulls/9", '{"state":"closed"}')).to be(true)
      expect(proxy.send(:destructive_request?, "post", "/repos/acme/widgets/issues/9/lock", "")).to be(true)
    ensure
      proxy&.stop
    end
  end

  it "refuses a lowercase destructive verb end to end through the proxy" do
    Dir.mktmpdir do |dir|
      proxy = local_proxy(dir)
      allow(Faraday).to receive(:delete)
      env = proxy.gh_environment
      host, port = env.fetch("GH_HOST").split(":")
      socket = TCPSocket.new(host, Integer(port))
      context = OpenSSL::SSL::SSLContext.new
      context.ca_file = env.fetch("SSL_CERT_FILE")
      context.verify_mode = OpenSSL::SSL::VERIFY_PEER
      tls = OpenSSL::SSL::SSLSocket.new(socket, context)
      tls.connect
      tls.write("delete /api/v3/repos/acme/widgets/git/refs/heads/main HTTP/1.1\r\nHost: #{env.fetch('GH_HOST')}\r\n" \
                "Authorization: token #{env.fetch('GH_ENTERPRISE_TOKEN')}\r\nContent-Length: 0\r\n\r\n")
      response = tls.read.to_s

      expect(response).to start_with("HTTP/1.1 502")
      expect(Faraday).not_to have_received(:delete)
    ensure
      tls&.close
      proxy&.stop
    end
  end

end
