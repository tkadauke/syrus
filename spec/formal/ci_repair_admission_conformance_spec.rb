require "rails_helper"
require "ostruct"

# Interleaving conformance for CiRepairAdmission.lean. Two real
# PollPullRequestJob#react_to_ci_failures calls, for different Jobs whose PRs
# share a base, are held together at active_ci_repair_for_same_base?. The
# launcher writes are serialized only to keep SQLite from turning the forced
# overlap into a database-busy error. Both poll-level lookups complete first;
# the real CI-repair launch gate must then admit only one of the two units.
RSpec.describe "CI repair admission model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) do
    Factories.repository(
      user: user,
      owner: "ci-admission-#{SecureRandom.hex(6)}",
      name: "widgets",
      ci_repair_enabled: true,
      main_branch_health_enabled: false
    )
  end
  let(:base_sha) { "b" * 40 }
  let(:failed_check) do
    {
      name: "test",
      status: "completed",
      conclusion: "failure",
      error_context: { parser: "summary", error_summary: "failed" }
    }
  end

  after do
    previous_lock_order_mode = Syrus::LockOrder::Checker.mode
    begin
      Syrus::LockOrder::Checker.mode = :record
      complete_memory_offboarding!(user)
    ensure
      Syrus::LockOrder::Checker.reset!
      Syrus::LockOrder::Checker.mode = previous_lock_order_mode
      ActiveRecord::Base.connection_handler.clear_all_connections!
    end
  end

  it "admits at most one autonomous repair for a shared repository base" do
    jobs = [ 41, 42 ].map do |issue_number|
      Factories.job_record(
        user: user,
        repository: repository,
        issue_number: issue_number,
        state: "approved",
        commits_behind_base: 0
      )
    end
    pollers = jobs.each_with_index.map { |job, index| build_poller(job, "#{index}" * 40) }
    launch_lock = Mutex.new
    lookup_results = Queue.new

    # The race under test is forced after each real lookup has observed the
    # initially clear state. Serialize only the subsequent SQLite writes;
    # launch and gate decisions stay production code.
    allow(WorkUnits::Launcher).to receive(:create_and_start!).and_wrap_original do |original, *args, **kwargs|
      launch_lock.synchronize { original.call(*args, **kwargs) }
    end
    pollers.each do |poller|
      allow(poller).to receive(:active_ci_repair_for_same_base?).and_wrap_original do |original|
        result = original.call
        lookup_results << result
        Thread.current[:ci_repair_admission_barrier]&.wait(:lookup_complete)
        result
      end
    end

    callers = pollers.map do |poller|
      lambda do |barrier|
        Thread.current[:ci_repair_admission_barrier] = barrier
        poller.send(:react_to_ci_failures)
      ensure
        Thread.current[:ci_repair_admission_barrier] = nil
      end
    end

    # This path launches two complete workflows. Under parallel CI load the
    # default five-second join budget can expire after both writers have made
    # correct progress, so retain a bounded but load-tolerant deadline here.
    run_concurrent_writers(callers, timeout: 90, barrier_timeout: 60)

    expect(2.times.map { lookup_results.pop }).to all(be(false))
    reserving = WorkUnit.where(
      repository: repository,
      kind: "ci_failure",
      state: WorkUnits::Gates::CiRepairSafety::RESERVING_STATES
    )
    expect(reserving.count).to eq(1)
    expect(reserving.first.workflow.artifact("base_sha")).to eq(base_sha)
  end

  private

  def build_poller(job, head_sha)
    poller = PollPullRequestJob.new
    poller.instance_variable_set(:@job, job)
    poller.instance_variable_set(:@pr, OpenStruct.new(head: OpenStruct.new(sha: head_sha), base: OpenStruct.new(sha: base_sha)))
    poller.instance_variable_set(:@slug, repository.slug)
    poller.instance_variable_set(:@manual, false)
    poller.instance_variable_set(:@agent_provider, nil)
    poller.instance_variable_set(
      :@client,
      instance_double(GithubClient, check_runs_detail_for: { any_failed?: true, failed_checks: [ failed_check ] })
    )

    allow(poller).to receive_messages(
      pr_checks_cache_allows_skip?: false,
      cache_pr_checks_state: nil,
      record_target_health_from_ci_checks: nil,
      ci_infrastructure_failure_only?: false,
      main_health_broken?: false,
      no_effective_ci_repair?: false,
      landing_workflow_active?: false,
      ci_repair_deferred_until_approval?: false,
      ci_repair_deferred_to_epic_merge_train?: false,
      ci_failure_cap_reached?: false,
      pending_ci_failure_run?: false,
      provider_circuit_open?: false,
      ci_repair_base_not_ready?: false,
      repairable_failed_checks: [ failed_check ],
      enrich_failed_check: failed_check,
      record_missed_target_edge_warnings!: nil
    )
    allow(CiRepair::TargetContext).to receive(:call).with(
      job: job,
      head_sha: head_sha,
      failed_checks: [ failed_check ]
    ).and_return(Struct.new(:failed_checks, :missed_edges).new([ failed_check ], []))
    poller
  end
end
