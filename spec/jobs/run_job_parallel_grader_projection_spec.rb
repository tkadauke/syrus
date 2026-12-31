require "rails_helper"
require "tmpdir"
require "fileutils"
require "open3"
require "shellwords"

RSpec.describe "RunJob distributed legacy grader projections", :ci_only do
  self.use_transactional_tests = false

  include ActiveJob::TestHelper

  let(:bare_remote_dir) { Pathname.new(Dir.mktmpdir("syrus-parallel-grader-bare")) }
  let(:data_root) { Dir.mktmpdir("syrus-parallel-grader-data") }
  let(:timing_log_path) { File.join(data_root, "grader-timing.log") }
  let(:user) { Factories.user(name: "Ada Lovelace", github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(
      user: user,
      owner: "acme",
      name: "parallel-graders",
      default_branch: "main",
      distributed_workflow_dag_enabled: true
    )
  end

  around do |example|
    previous_data_root = ENV["SYRUS_DATA_ROOT"]
    ENV["SYRUS_DATA_ROOT"] = data_root
    clear_persisted_records!
    clear_enqueued_jobs
    example.run
  ensure
    clear_enqueued_jobs
    clear_persisted_records!
    ENV["SYRUS_DATA_ROOT"] = previous_data_root
    FileUtils.rm_rf(bare_remote_dir)
    FileUtils.rm_rf(data_root)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  before do
    seed_remote_with_parallel_graders
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    allow_any_instance_of(Repository).to receive(:remote_url).and_return("file://#{bare_remote_dir}")
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("file://#{bare_remote_dir}")
    allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call("file://#{bare_remote_dir}") }
    allow(SyrusVersion).to receive(:hostname) { Thread.current[:syrus_test_worker_hostname] || "worker-main" }
    allow(WorkerStorageIdentity).to receive(:queue_key) { Thread.current[:syrus_test_worker_storage_key] || "storage-main" }
    allow(InstanceVersion).to receive(:worker_queue_live?).and_return(true)
    # Grader fan-out admission falls back to this host's CPU- and
    # memory-derived capacity when no worker heartbeat is live. A small host
    # admits one grader and defers the other, so pin room for both: this
    # example is about the two overlapping, not about admission.
    allow(RunHostAdmissionCapacity).to receive(:host_compute_capacity).and_return(8)
  end

  it "runs materialized legacy grader projections with overlapping wall-clock windows across simulated workers" do
    job = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "running", branch_name: "syrus/direct-parallel")
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: job.agent_provider, state: "running")
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 1, iteration: 1)
    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 0,
      iteration: 1,
      next_step_id: collect.id,
      placement_policy: Step::PlacementPolicy::CONTROL_PLANE
    )
    fanout_run = fanout.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)

    clear_enqueued_jobs
    RunJob.perform_now(fanout_run.id)

    grader_steps = workflow.reload.steps.where(kind: "grader").order(:position).to_a
    expect(grader_steps.map { |step| step.details.fetch("name") }).to eq(%w[alpha beta])
    expect(grader_steps).to all(have_attributes(next_step_id: collect.id))
    expect(collect.reload.depends_on_step_ids).to eq(grader_steps.map(&:id))
    grader_steps.each do |step|
      expect(step.runs.sole).to be_queued
      expect(RunJob).to have_been_enqueued.with(step.runs.sole.id).once
    end

    perform_grader_runs_concurrently!(grader_steps.map { |step| step.runs.sole })

    collect_run = collect.reload.runs.sole
    RunJob.perform_now(collect_run.id) if collect_run.queued?

    expect(grader_steps.map(&:reload)).to all(be_succeeded)
    expect(collect.reload).to be_succeeded
    expect(workflow.reload).to be_succeeded
    expect(workflow.worker_hostname).to eq("worker-main")
    expect(workflow.worker_storage_key).to eq("storage-main")
    expect(GraderConclusion.where(workflow: workflow).where.not(grader_name: GraderConclusion::AGGREGATE_NAME).pluck(:grader_name, :status)).to contain_exactly(
      [ "alpha", "passed" ],
      [ "beta", "passed" ]
    )
    expect(GraderConclusion.aggregate.where(workflow: workflow).sole.status).to eq("passed")
    expect(overlapping_timing_windows?).to be(true)
    expect(workflow.artifact("grader_loops").first).to include(
      "grader_count" => grader_steps.size,
      "failed_required_count" => 0
    )
    expect(workflow.artifact("grader_loops").first.fetch("wall_clock_s")).to be > 0
    expect(workflow.artifact("grader_loops").first.fetch("summed_duration_s")).to be > 0
  end

  private

  def perform_grader_runs_concurrently!(runs)
    errors = Queue.new
    threads = runs.map do |run|
      name = run.step.details.fetch("name")
      Thread.new do
        Thread.current[:syrus_test_worker_storage_key] = "storage-#{name}"
        Thread.current[:syrus_test_worker_hostname] = "worker-#{name}"
        ActiveRecord::Base.connection_pool.with_connection do
          RunJob.perform_now(run.id)
        rescue StandardError => e
          errors << e
        end
      ensure
        Thread.current[:syrus_test_worker_storage_key] = nil
        Thread.current[:syrus_test_worker_hostname] = nil
      end
    end
    threads.each(&:join)
    raise errors.pop unless errors.empty?
  end

  def overlapping_timing_windows?
    events = File.readlines(timing_log_path, chomp: true)
    starts = %w[alpha beta].map { |name| events.index("#{name} start") }
    finishes = %w[alpha beta].map { |name| events.index("#{name} finish") }
    starts.none?(nil) && finishes.none?(nil) && starts.max < finishes.min
  end

  def seed_remote_with_parallel_graders
    Dir.mktmpdir("syrus-parallel-grader-seed") do |seed|
      sh("git init -q -b main #{seed}")
      File.write(File.join(seed, "README.md"), "parallel graders\n")
      File.write(File.join(seed, ".syrus.yml"), <<~YAML)
        prepare: []
        grade:
          - name: alpha
            run: #{grader_command("alpha").to_json}
          - name: beta
            run: #{grader_command("beta").to_json}
      YAML
      sh("git -C #{seed} add README.md .syrus.yml")
      sh("git -C #{seed} commit -q -m 'seed parallel graders'")
      FileUtils.mkdir_p(bare_remote_dir.dirname)
      sh("git clone -q --bare #{seed} #{bare_remote_dir}")
    end
  end

  def grader_command(name)
    <<~RUBY.squish
      ruby -e 'path, name = ARGV;
      File.open(path, "a") { |file| file.puts "\#{name} start" };
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60;
      until File.readlines(path).count { |line| line.chomp.end_with?(" start") } >= 2;
        raise "\#{name} timed out waiting for its peer" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline;
        sleep 0.05;
      end;
      File.open(path, "a") { |file| file.puts "\#{name} finish" };
      puts "\#{name} passed"' #{Shellwords.escape(timing_log_path)} #{Shellwords.escape(name)}
    RUBY
  end

  def clear_persisted_records!
    # The graders really run, so their spawned-process rows (which belong to
    # no user) would otherwise outlive this non-transactional example and
    # leak into every later spec that lists processes.
    SpawnedProcess.delete_all
    User.find_each { |user| complete_memory_offboarding!(user) }
    Feature.where(slug: "distributed_workflow_dag").delete_all
    AppSetting.delete_all
  end

  def sh(command)
    out, err, status = Open3.capture3(
      {
        "GIT_AUTHOR_NAME" => "Seed",
        "GIT_AUTHOR_EMAIL" => "seed@example.com",
        "GIT_COMMITTER_NAME" => "Seed",
        "GIT_COMMITTER_EMAIL" => "seed@example.com"
      },
      command
    )
    raise "command failed: #{command}\n#{out}\n#{err}" unless status.success?

    out
  end
end
