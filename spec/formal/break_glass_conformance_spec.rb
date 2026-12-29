require "rails_helper"

RSpec.describe "Break-glass worker and budget conformance" do
  let(:workflow) { Workflow.create!(job: Factories.job, trigger_kind: "break_glass_repair", agent_provider: "codex") }
  let(:step) { Step.create!(workflow: workflow, kind: "break_glass_repair", position: 0) }

  let(:prepare) { Step.create!(workflow: workflow, kind: "prepare", position: 1) }
  let(:grader) do
    Step.create!(workflow: workflow, kind: "grader", position: 2,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "name" => "mac", "required_capabilities" => { "os" => [ "macos" ], "arch" => [ "arm64" ] } })
  end

  it "routes the workspace and retries to standard Linux workers while independent graders use their own Mac queue" do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    rows = FormalConformance.cases("break_glass")
    expect(rows.size).to eq(72)
    rows.uniq { |row| row.values_at("distributed", "repair", "workflow", "ghPassed", "healthy") }.each do |row|
      workflow.trigger_kind = row.fetch("workflow") ? "break_glass_repair" : "retry"
      candidate = row.fetch("repair") ? step : prepare
      candidate = grader if row.fetch("distributed")
      resolver = RunQueueResolver.new(workflow: workflow, step: candidate)
      failed = []
      failed << "git" unless row.fetch("healthy")
      failed << "gh" unless row.fetch("ghPassed")
      diagnostics = { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => { "failed" => failed } }
      # Stub the live Solid Queue heartbeat boundary in the single-database test environment.
      allow(resolver).to receive(:live_worker_payloads).and_return([
        { hostname: "linux", queues: [ "runs" ], capability_diagnostics: diagnostics,
          capabilities: { "os" => [ "linux" ] } },
        { hostname: "mac", queues: [ "runs-macos-arm64" ], capability_diagnostics: diagnostics,
          capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] } }
      ])
      decision = resolver.resolve
      expect(decision.queue_name).to eq(row.fetch("distributed") ? "runs-macos-arm64" : "runs")
      expect(decision.requirements).not_to have_key("toolchain")
      expect(decision.blocked?).to eq(!row.fetch("eligible")), row.inspect
    end
  end

  it "matches stop polls and classified failures at both budget boundaries" do
    freeze_time do
      run = Run.new(step: step)
      FormalConformance.cases("break_glass").uniq { |row| row.values_at("elapsed", "calls", "requested", "timedOut") }.each do |row|
        budget = ManualAgenticRun::Budget.new(started_at: row.fetch("elapsed").seconds.ago, calls: row.fetch("calls"))
        run.agent_budget = budget
        runner = ProcessRunner.new(env: {}, command: [ "true" ], mounts: ProcessRunner.probe_mounts,
          network: "grader", timeout: 1, kind: "agent", run: run, stop_requested: -> { row.fetch("requested") })
        expect(runner.instance_variable_get(:@stop_requested).call).to eq(row.fetch("stop"))
        expect(budget.exhausted?).to eq(!row.fetch("remaining"))
        expect(failure_limit(budget, row.fetch("timedOut"))).to eq(row.fetch("failure"))
      end
    end
  end

  it "matches the confirmation, broker peer and proxy connection gates" do
    rows = FormalConformance.cases("break_glass").uniq { |row| row.values_at("confirmed", "agentMember", "providerMember") }
    expect(rows.size).to eq(8)
    run = Run.create!(job: workflow.job, step: step, trigger_kind: workflow.trigger_kind, agent_provider: "codex")
    repository = workflow.job.repository
    installation = instance_double(Installation, active?: true, covers_repository?: true,
      scoped_token: { token: "fixture", expires_at: 15.minutes.from_now })
    allow(repository).to receive_messages(installation:, github_repository_id: 123)
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(Rails.root)
    upstream = stub_request(:get, "https://api.github.com/repos/#{repository.slug}")
      .with(headers: { "Authorization" => "Bearer fixture" }).to_return(body: "accepted")

    Dir.mktmpdir do |dir|
      # Replace the CLI and upstream only. The client crosses both local sockets.
      provider = File.join(dir, "gh")
      File.write(provider, <<~'SCRIPT')
        #!/usr/local/bin/ruby
        exit if ARGV.first == "--version"
        require "net/http"
        http = Net::HTTP.new("127.0.0.1", ENV.fetch("GH_HOST").split(":").last.to_i, nil)
        http.use_ssl = true
        http.ca_file = ENV.fetch("SSL_CERT_FILE")
        response = http.get(ARGV.last, "Authorization" => "token #{ENV.fetch('GH_ENTERPRISE_TOKEN')}")
        puts response.body
      SCRIPT
      File.chmod(0o755, provider)
      rows.each do |row|
        workflow.set_artifact!("manual_agentic_run_github_access", row.fetch("confirmed"))
        access = ManualAgenticRun::GithubAccess.for(run)
        allow(access).to receive_messages(real_command: provider, wrapper_directory: Rails.root.join("bin/github-broker").to_s)
        env = access.environment
        broker = ManualAgenticRun::GithubAccess::REGISTRY[run.id]
        expect(broker.present?).to eq(row.fetch("confirmed"))
        allowed = false
        if broker
          # An absent local binding simulates a connection outside the provider tree.
          allow(broker.instance_variable_get(:@provider_tree)).to receive(:bind) unless row.fetch("providerMember")
          broker.agent_tree.bind(Process.pid) if row.fetch("agentMember")
          output, error, status = Open3.capture3(env, "gh", "api", "/repos/#{repository.slug}")
          expect(status.exitstatus).to eq(row.fetch("agentMember") ? 0 : 77), error
          allowed = output.strip == "accepted"
        end
        expect(allowed).to eq(row.fetch("brokerAllowed")), row.inspect
      ensure
        ManualAgenticRun::GithubAccess.cleanup(run)
      end
    end
    expect(upstream).to have_been_requested.once
  end

  def failure_limit(budget, timed_out)
    budget.check!(timed_out: timed_out)
    "none"
  rescue Steps::Base::StepFailed => error
    expect(error.problem.code).to eq("repair_budget_exhausted")
    error.evidence.fetch(:limit)
  end
end
