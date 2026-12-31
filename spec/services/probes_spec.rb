require "rails_helper"

RSpec.describe Probes do
  let(:job) { Factories.job_with_run }
  let(:repository) { job.repository }

  def circuit(open:, usage_limit: false, retry_after: nil, reason: "degraded")
    ProviderCircuitBreaker::Decision.new(
      provider: "claude", open: open, reason: reason, retry_after: retry_after, failure_count: 5, job_count: 3,
      signature: nil, usage_limit: usage_limit
    )
  end

  describe Probes::Result do
    it "is typed: a status from the closed set, a symbol code and structured evidence" do
      result = described_class.new(probe: "db_health", status: :failed, code: "db_unreachable", evidence: { a: 1 })

      expect(result).to have_attributes(probe: :db_health, code: :db_unreachable, evidence: { a: 1 })
      expect(result).to be_failed
      expect(result).not_to be_passed
      expect(result.as_json).to include(probe: :db_health, status: :failed, code: :db_unreachable)
    end

    it "refuses a status outside the set" do
      expect { described_class.new(probe: :x, status: :maybe) }.to raise_error(ArgumentError, /unknown probe status/)
    end

    it "does not count an unavailable probe as passed" do
      result = described_class.new(probe: :x, status: :unavailable)

      expect(result).to be_unavailable
      expect(result).not_to be_passed
    end
  end

  describe "the registry" do
    it "names every probe and resolves each by name" do
      expect(described_class.registry.keys).to match_array(
        %i[provider_health rate_limit_window base_branch_exists capable_worker_live github_health db_health admission_budget network repository_config]
      )
      expect(described_class.fetch(:db_health)).to eq(Probes::DbHealth)
      expect { described_class.fetch(:nope) }.to raise_error(KeyError)
    end

    it "chooses a probe from a declared Problem code, never from text" do
      expect(described_class.for_problem("prepare_network_transient")).to eq(Probes::Network)
      expect(described_class.for_problem("github_api_transient")).to eq(Probes::GithubHealth)
      expect(described_class.for_problem("database_lock")).to eq(Probes::DbHealth)
      expect(described_class.for_problem("worker_died")).to be_nil
    end

    it "only maps codes to probes in the registry" do
      expect(described_class::FOR_PROBLEM.values).to all(satisfy { |name| described_class.registry.key?(name) })
    end
  end

  describe Probes::ProviderHealth do
    it "passes when the provider's circuit is closed" do
      allow(ProviderCircuitBreaker).to receive(:call).and_return(circuit(open: false))
      allow(AgentProviders).to receive(:for).with("claude").and_return(Class.new)

      expect(described_class.call(provider: "claude")).to be_passed
    end

    it "fails with the circuit's retry time when it is open" do
      retry_at = 10.minutes.from_now
      allow(ProviderCircuitBreaker).to receive(:call).and_return(circuit(open: true, retry_after: retry_at))
      allow(AgentProviders).to receive(:for).and_return(Class.new)

      result = described_class.call(provider: "claude")

      expect(result).to be_failed
      expect(result).to have_attributes(code: :provider_circuit_open, retry_at: retry_at)
    end

    it "fails with the provider's declared code when it is not configured" do
      allow(AgentProviders).to receive(:for).and_raise(AgentProviders::ConfigurationError.new("no key", problem_code: :provider_auth_or_config))

      expect(described_class.call(provider: "claude")).to have_attributes(status: :failed, code: :provider_auth_or_config)
    end
  end

  describe Probes::RateLimitWindow do
    it "passes while no limit holds the circuit open" do
      allow(ProviderCircuitBreaker).to receive(:call).and_return(circuit(open: false))

      expect(described_class.call(provider: "claude")).to be_passed
    end

    it "fails until the limit's window resets" do
      reset = 2.hours.from_now
      allow(ProviderCircuitBreaker).to receive(:call).and_return(circuit(open: true, usage_limit: true, retry_after: reset))

      expect(described_class.call(provider: "claude")).to have_attributes(status: :failed, code: :rate_limit_window_open, retry_at: reset)
    end

    it "does not treat an open circuit with no limit as a rate-limit window" do
      allow(ProviderCircuitBreaker).to receive(:call).and_return(circuit(open: true))

      expect(described_class.call(provider: "claude")).to be_passed
    end
  end

  describe Probes::BaseBranchExists do
    it "passes when the branch resolves" do
      stub_repository_content(repository, files: { "a" => "b" }, ref: "main")

      expect(described_class.call(repository: repository, branch: "main")).to be_passed
    end

    it "fails with base_branch_missing when the remote has no such branch" do
      stub_repository_content(repository, files: { "a" => "b" }, ref: "main")

      result = described_class.call(repository: repository, branch: "gone")

      expect(result).to have_attributes(status: :failed, code: :base_branch_missing)
      expect(result.evidence).to include(branch: "gone")
    end

    it "is unavailable, not missing, when the content cannot be read" do
      stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("rate limited"))

      expect(described_class.call(repository: repository, branch: "main")).to have_attributes(status: :unavailable, code: :content_unavailable)
    end
  end

  describe Probes::CapableWorkerLive do
    it "passes when a capable worker is live" do
      allow(RunQueueResolver).to receive(:live_capable_worker?).and_return(true)

      expect(described_class.call(queue: "runs", requirements: { "os" => [ "linux" ] })).to be_passed
    end

    it "fails when none is" do
      allow(RunQueueResolver).to receive(:live_capable_worker?).and_return(false)

      expect(described_class.call(queue: "runs-macos", requirements: { "os" => [ "macos" ] })).to have_attributes(
        status: :failed, code: :no_capable_worker
      )
    end
  end

  describe Probes::GithubHealth do
    it "passes when no API block is recorded for the owner" do
      expect(described_class.call(repository: repository)).to be_passed
    end

    it "fails while the owner's GitHub API is blocked" do
      repository.user.mark_gh_api_blocked!("rate limited")

      expect(described_class.call(repository: repository)).to have_attributes(status: :failed, code: :github_api_blocked)
    end
  end

  describe Probes::DbHealth do
    it "passes when the database answers" do
      expect(described_class.call).to be_passed
    end

    it "fails when it does not" do
      allow(ActiveRecord::Base.connection).to receive(:select_value).and_raise(ActiveRecord::ConnectionNotEstablished)

      expect(described_class.call).to have_attributes(status: :failed, code: :db_unreachable)
    end
  end

  describe Probes::AdmissionBudget do
    let(:workflow) { job.latest_workflow }

    def decision(action, delay_until: nil)
      WorkflowAdmissionBudget::Decision.new(action: action, reason: "pressure", pressure: {}, delay_until: delay_until, override: false, details: {})
    end

    it "passes when the budget admits the workflow" do
      allow(WorkflowAdmissionBudget).to receive(:call).and_return(decision("admit_now"))

      expect(described_class.call(workflow: workflow)).to be_passed
    end

    it "fails until the budget's delay is over" do
      delay = 7.minutes.from_now
      allow(WorkflowAdmissionBudget).to receive(:call).and_return(decision("delay_until", delay_until: delay))

      expect(described_class.call(workflow: workflow)).to have_attributes(status: :failed, code: :admission_budget_exhausted, retry_at: delay)
    end
  end

  describe Probes::Network do
    around do |example|
      original = described_class.connector
      example.run
    ensure
      described_class.connector = original
    end

    it "passes when any registry host connects" do
      described_class.connector = ->(host) { host == "rubygems.org" }

      expect(described_class.call).to be_passed
    end

    it "fails when no host connects, and counts a refused connection as not connecting" do
      described_class.connector = ->(_host) { raise Errno::ECONNREFUSED }

      expect(described_class.call).to have_attributes(status: :failed, code: :network_unreachable)
    end
  end

  describe Probes::RepositoryConfig do
    def resolved(outcome, note: nil)
      RepoDefaultBranchSyrusYml::Result.new(config: nil, source: ".syrus.yml", note: note, outcome: outcome)
    end

    it "passes for a parsed or absent configuration" do
      allow_any_instance_of(RepoDefaultBranchSyrusYml).to receive(:resolve).and_return(resolved(:absent))

      expect(described_class.call(repository: repository)).to be_passed
    end

    it "fails for an invalid configuration" do
      allow_any_instance_of(RepoDefaultBranchSyrusYml).to receive(:resolve).and_return(resolved(:invalid, note: "bad yaml"))

      expect(described_class.call(repository: repository)).to have_attributes(status: :failed, code: :syrus_yml_invalid)
    end

    it "is unavailable when the configuration cannot be read" do
      allow_any_instance_of(RepoDefaultBranchSyrusYml).to receive(:resolve).and_return(resolved(:unavailable))

      expect(described_class.call(repository: repository)).to have_attributes(status: :unavailable, code: :config_unreadable)
    end
  end
end
