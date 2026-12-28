# frozen_string_literal: true

require "rails_helper"
require "erb"
require "open3"
require "rbconfig"
require "yaml"

# The multi-node deployment splits queues across two worker configs selected per
# pod via SOLID_QUEUE_CONFIG, while single-host / Compose keeps running the full
# config/queue.yml on one worker. These invariants guard both properties:
#   - Compose safety: a default Linux queue.yml worker covers every Linux queue.
#   - Clean split:    home ∪ this host's compute queues must equal queue.yml's
#                     queues for the same host class, with heavy/search queues
#                     partitioned (no queue orphaned, none double-run across
#                     the two tiers).
#   - Capability lanes: documented compute worker capabilities cover every
#                     capability-specific Run queue without making native
#                     workers consume broad Linux work.
#   - Resume affinity: every worker config must consume this pod's own
#                     resume-<worker-storage-key> queue.
RSpec.describe "queue partitioning" do
  ROOT = Rails.root

  # The app's full queue vocabulary. Sources of truth:
  #   :runs / :merges             — Workflows::*.queue_name (workflow templates)
  #   :chat / :videos / etc.      — queue_as on non-workflow ActiveJob classes.
  BASE_APP_QUEUES = %w[
    runs
    merges
    runtime_image_builds
    chat
    videos
    control_plane
    operator_actions
    polling
    indexing
    cleanup
    low_priority_maintenance
    connectivity
    plugin_*
  ].freeze
  CAPABILITY_COMPUTE_QUEUES = %w[
    runs-linux-amd64
    runs-macos-arm64
    merges-linux-amd64
    merges-macos-arm64
  ].freeze

  # Where each non-resume queue must run in the multi-node split.
  HOME_QUEUES = %w[
    chat
    videos
    control_plane
    operator_actions
    polling
    indexing
    cleanup
    low_priority_maintenance
    connectivity
    plugin_*
  ].freeze
  LINUX_COMPUTE_QUEUES = %w[
    runs
    runs-linux-amd64
    merges
    merges-linux-amd64
    runtime_image_builds
  ].freeze
  MACOS_COMPUTE_QUEUES = %w[runs-macos-arm64 merges-macos-arm64].freeze

  def load_config(relative, capabilities: nil)
    previous = ENV["SYRUS_WORKER_CAPABILITIES"]
    ENV["SYRUS_WORKER_CAPABILITIES"] = capabilities if capabilities
    raw = File.read(ROOT.join(relative))
    YAML.safe_load(ERB.new(raw).result, aliases: true, permitted_classes: [ Symbol ])
  ensure
    previous.nil? ? ENV.delete("SYRUS_WORKER_CAPABILITIES") : ENV["SYRUS_WORKER_CAPABILITIES"] = previous
  end

  # All queue tokens (space-separated within each worker's "queues" string)
  # declared in the `default` section, split into resume vs the rest.
  def queues_for(relative, capabilities: nil)
    workers = Array(load_config(relative, capabilities: capabilities).dig("default", "workers"))
    # Each worker's `queues` is a YAML array (multi-queue) or a bare string
    # (single queue). Array() normalizes both to a clean token list — do NOT
    # split on whitespace, since a queue name never contains a space and a
    # space-joined string is itself the bug this spec guards against.
    tokens = workers.flat_map { |w| Array(w["queues"]).map(&:to_s) }
    targeted, regular = tokens.partition { |q| q.start_with?("resume-", "worker-") }
    resume, dispatch = targeted.partition { |q| q.start_with?("resume-") }
    { resume: resume, dispatch: dispatch, regular: regular }
  end

  it "connects the separate GitHub CLI image to the break-glass queue" do
    image = ROOT.join("Dockerfile.break-glass").read
    expect(image).to include("apt-get install -y --no-install-recommends gh", "gh --version")
    capabilities = image[/^ENV SYRUS_WORKER_CAPABILITIES=(\S+)/, 1]
    config = image[/SOLID_QUEUE_CONFIG=(\S+)/, 1]
    expect(queues_for(config, capabilities: capabilities)[:regular]).to include("runs_gh_broker")
    expect(queues_for(config, capabilities: "os:linux")[:regular]).not_to include("runs_gh_broker")
  end

  it "declares every multi-queue worker as a YAML array, not a space/comma-joined string" do
    # Solid Queue 1.4 does not split a space- or comma-separated queue string:
    # `Array("resume-x runs")` is one literal phantom queue, so the worker
    # claims zero jobs. Every queue token must be one clean queue name.
    %w[config/queue.yml config/queue.home.yml config/queue.compute.yml].each do |config|
      load_config(config).each_value do |section|
        next unless section.is_a?(Hash)

        Array(section["workers"]).each do |worker|
          Array(worker["queues"]).each do |queue|
            expect(queue.to_s).not_to match(/[,\s]/),
              "#{config}: queue #{queue.inspect} must be one clean name — use a YAML array for multiple queues"
          end
        end
      end
    end
  end

  it "renders queue config ERB before Rails and Active Support are loaded" do
    script = <<~RUBY
      require "erb"
      Dir["config/queue*.yml"].sort.each { |path| ERB.new(File.read(path)).result }
    RUBY

    _stdout, stderr, status = Open3.capture3(
      { "SYRUS_WORKER_CAPABILITIES" => nil },
      RbConfig.ruby,
      "-e",
      script,
      chdir: ROOT.to_s
    )

    expect(status).to be_success, stderr
  end

  # The run pool's thread count and the admission semaphore's ration have to be
  # the same number. They were not: queue.yml hardcoded 3 threads while
  # RunHostAdmission rationed against RunProcessParallelism.host_capacity, so a
  # pod with an 8-core limit admitted 6 concurrent runs and only ever claimed
  # 3. The claim concurrency, not the CPU budget, was the binding constraint,
  # and widening a pod's CPU limit changed nothing at all.
  # Every config that defines a run pool, not just queue.yml. Production
  # compute pods select config/queue.compute.yml through SOLID_QUEUE_CONFIG, so
  # a fix applied only to queue.yml -- the Compose/single-host config -- is
  # inert where it matters, and a spec that only reads queue.yml still passes.
  RUN_POOL_CONFIGS = %w[config/queue.yml config/queue.compute.yml].freeze

  describe "run pool sizing" do
    def rendered_run_threads(path)
      raw = File.read(ROOT.join(path))
      YAML.safe_load(ERB.new(raw).result, aliases: true, permitted_classes: [ Symbol ])
          .fetch("default").fetch("workers").first.fetch("threads")
    end

    it "covers every config that declares a run pool" do
      declaring = Dir[ROOT.join("config/queue*.yml").to_s].select { |path| File.read(path).include?("JOB_CONCURRENCY") }
      expect(declaring.map { |path| Pathname.new(path).relative_path_from(ROOT).to_s })
        .to match_array(RUN_POOL_CONFIGS)
    end

    RUN_POOL_CONFIGS.each do |path|
      it "sizes #{path}'s run pool from the CPU budget rather than a fixed number" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(7)
        stub_const("ENV", ENV.to_h.except("JOB_CONCURRENCY"))

        expect(rendered_run_threads(path)).to eq(7)
      end

      it "still honors an explicit JOB_CONCURRENCY override in #{path}" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(7)
        stub_const("ENV", ENV.to_h.merge("JOB_CONCURRENCY" => "2"))

        expect(rendered_run_threads(path)).to eq(2)
      end
    end
  end

  describe "merge pool sizing" do
    def rendered_merge_threads(path)
      raw = File.read(ROOT.join(path))
      workers = YAML.safe_load(ERB.new(raw).result, aliases: true, permitted_classes: [ Symbol ])
        .fetch("default").fetch("workers")
      workers.find { |worker| Array(worker["queues"]).include?("merges") }.fetch("threads")
    end

    it "covers every config that declares a merge pool" do
      declaring = Dir[ROOT.join("config/queue*.yml").to_s].select { |path| File.read(path).include?("MERGE_CONCURRENCY") }
      expect(declaring.map { |path| Pathname.new(path).relative_path_from(ROOT).to_s })
        .to match_array(RUN_POOL_CONFIGS)
    end

    # Regression: a fixed five threads let a 16-core host claim only five
    # graders while more sat ready on `merges`.
    RUN_POOL_CONFIGS.each do |path|
      it "sizes #{path}'s merge pool from the CPU budget on a large host" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(16)
        stub_const("ENV", ENV.to_h.except("MERGE_CONCURRENCY", "JOB_CONCURRENCY"))

        expect(rendered_merge_threads(path)).to eq(16)
      end

      it "keeps at least five merge threads on a small host in #{path}" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(3)
        stub_const("ENV", ENV.to_h.except("MERGE_CONCURRENCY", "JOB_CONCURRENCY"))

        expect(rendered_merge_threads(path)).to eq(5)
      end

      # Regression: the merge pool read the host's CPU budget while the run
      # pool honored JOB_CONCURRENCY, so the thread-budget check that pins
      # JOB_CONCURRENCY and DB_POOL failed on a large grader host and passed
      # on a small one.
      it "sizes #{path}'s merge pool from JOB_CONCURRENCY when it is set" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(16)
        stub_const("ENV", ENV.to_h.except("MERGE_CONCURRENCY").merge("JOB_CONCURRENCY" => "6"))

        expect(rendered_merge_threads(path)).to eq(6)
      end

      it "still honors an explicit MERGE_CONCURRENCY override in #{path}" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(16)
        stub_const("ENV", ENV.to_h.except("JOB_CONCURRENCY").merge("MERGE_CONCURRENCY" => "2"))

        expect(rendered_merge_threads(path)).to eq(2)
      end
    end
  end

  it "keeps queue.yml a complete single-worker config (Compose / single-host)" do
    expect(queues_for("config/queue.yml", capabilities: "os:linux")[:regular].uniq)
      .to match_array(HOME_QUEUES + LINUX_COMPUTE_QUEUES)
  end

  it "does not leave job classes on queues no worker consumes" do
    job_files = Dir.glob(ROOT.join("{app,plugins/*/app}/jobs/**/*.rb").to_s)
    declarations = job_files.flat_map do |path|
      File.readlines(path).filter_map do |line|
        match = line.match(/\bqueue_as\s+:(\w+)/)
        next unless match

        [ path.delete_prefix("#{ROOT}/"), match[1] ]
      end
    end

    unknown = declarations.reject do |_path, queue|
      BASE_APP_QUEUES.any? { |pattern| File.fnmatch?(pattern, queue) }
    end
    message = "job classes declare unconsumed queues: " \
              "#{unknown.map { |path, queue| "#{path} => #{queue}" }.join(", ")}"
    expect(unknown).to be_empty, message
  end

  it "uses Solid Queue's trailing wildcard to consume external plugin queues" do
    expect(queues_for("config/queue.yml")[:regular]).to include("plugin_*")
    expect(queues_for("config/queue.home.yml")[:regular]).to include("plugin_*")
    selector = SolidQueue::QueueSelector.new([ "plugin_*" ], SolidQueue::ReadyExecution)
    expect(selector.send(:prefixed_name?, "plugin_*")).to be(true)
    expect(selector.send(:prefixes)).to eq([ "plugin!_%" ])
  end

  it "keeps default plugin worker threads within the configured database pool budget" do
    %w[config/queue.yml config/queue.home.yml].each do |config|
      plugin_worker = load_config(config).fetch("default").fetch("workers")
        .find { |worker| worker["queues"] == "plugin_*" }

      expect(plugin_worker.fetch("threads")).to eq(6), config
    end
  end

  # The check above only sees `queue_as` in app/jobs. Framework jobs subclass
  # ActiveJob::Base directly, so they miss ApplicationJob's `queue_as
  # :control_plane` and use framework-owned defaults such as :default or
  # :mailers — which no worker consumes, so they are enqueued and then never
  # claimed. This caught Active Storage silently stranding every attachment
  # analysis in production.
  it "does not leave framework-owned jobs on queues no worker consumes" do
    framework_jobs = [
      ActionMailer::MailDeliveryJob.new("PasswordsMailer", "reset", "deliver_now", args: []),
      ActiveStorage::AnalyzeJob.new,
      ActiveStorage::PurgeJob.new
    ]

    stranded = framework_jobs.filter_map do |job|
      queue = job.queue_name.to_s
      [ job.class.name, queue ] unless BASE_APP_QUEUES.include?(queue)
    end

    message = "framework jobs resolve to unconsumed queues: " \
              "#{stranded.map { |name, queue| "#{name} => #{queue}" }.join(", ")}"
    expect(stranded).to be_empty, message
  end

  it "routes only the search-bound + light queues to the home worker" do
    expect(queues_for("config/queue.home.yml")[:regular].uniq).to match_array(HOME_QUEUES)
  end

  it "routes only the heavy search-free queues to the compute worker" do
    expect(queues_for("config/queue.compute.yml", capabilities: "os:linux")[:regular].uniq)
      .to match_array(LINUX_COMPUTE_QUEUES)
  end

  it "routes macOS compute workers only to macOS capability queues" do
    expect(queues_for("config/queue.compute.yml", capabilities: "os:macos")[:regular].uniq)
      .to match_array(MACOS_COMPUTE_QUEUES)
  end

  it "documents worker configs for every capability queue" do
    linux = queues_for("config/queue.compute.yml", capabilities: "os:linux")[:regular].uniq
    macos = queues_for("config/queue.compute.yml", capabilities: "os:macos")[:regular].uniq

    expect(linux | macos).to include(*CAPABILITY_COMPUTE_QUEUES)
  end

  it "partitions every app queue across home and compute with no orphan or overlap" do
    home = queues_for("config/queue.home.yml")[:regular].uniq
    compute = queues_for("config/queue.compute.yml", capabilities: "os:linux")[:regular].uniq

    expect(home & compute).to be_empty, "a queue is double-run across tiers: #{(home & compute).inspect}"
    expect((home | compute)).to match_array(HOME_QUEUES + LINUX_COMPUTE_QUEUES)
  end

  it "gives every worker config this data root's resume queue" do
    expected = WorkerStorageIdentity.queue_name
    expect(expected).to start_with("resume-")

    %w[config/queue.yml config/queue.home.yml config/queue.compute.yml].each do |config|
      resume = queues_for(config)[:resume].uniq
      expect(resume).to eq([ expected ]),
        "#{config} must consume exactly its own resume queue, got #{resume.inspect}"
    end
  end

  it "gives run workers a hostname-specific dispatch queue" do
    expected = WorkerStorageIdentity.dispatch_queue_name
    expect(expected).to start_with("worker-")

    expect(queues_for("config/queue.yml")[:dispatch].uniq).to eq([ expected ])
    expect(queues_for("config/queue.compute.yml")[:dispatch].uniq).to eq([ expected ])
    expect(queues_for("config/queue.home.yml")[:dispatch]).to be_empty
  end

  # Solid Queue claims from a worker's queues in the order listed. A resume
  # queue holds Runs that need this data root and can run nowhere else; the
  # dispatch queue holds reroutes that can be refused and sent elsewhere. With
  # the dispatch queue first, a grader burst kept every run thread busy and a
  # merge train's storage-pinned landing_fix sat ready behind it.
  it "claims the resume queue before the dispatch queue and fresh work" do
    %w[config/queue.yml config/queue.compute.yml].each do |config|
      run_worker = Array(load_config(config, capabilities: "os:linux").dig("default", "workers"))
        .find { |worker| Array(worker["queues"]).map(&:to_s).include?(WorkerStorageIdentity.dispatch_queue_name) }
      queues = Array(run_worker["queues"]).map(&:to_s)

      expect(queues.first(2)).to eq([ WorkerStorageIdentity.queue_name, WorkerStorageIdentity.dispatch_queue_name ]),
        "#{config} run worker queue order: #{queues.inspect}"
    end
  end

  describe "runtime image build plane partitioning" do
    def build_workers(config, capabilities: nil)
      Array(load_config(config, capabilities: capabilities).dig("default", "workers"))
        .select { |worker| Array(worker["queues"]).map(&:to_s).include?("runtime_image_builds") }
    end

    it "runs builds on their own pool, never sharing threads with agent runs or control-plane work" do
      %w[config/queue.yml config/queue.compute.yml].each do |config|
        workers = build_workers(config, capabilities: "os:linux")
        expect(workers.size).to eq(1), config
        expect(Array(workers.first["queues"]).map(&:to_s)).to eq([ "runtime_image_builds" ])
        expect(workers.first["threads"]).to eq(2)
      end
    end

    it "bounds the build pool by RUNTIME_IMAGE_BUILD_THREADS" do
      stub_const("ENV", ENV.to_h.merge("RUNTIME_IMAGE_BUILD_THREADS" => "1"))
      expect(build_workers("config/queue.compute.yml", capabilities: "os:linux").first["threads"]).to eq(1)
    end

    it "never claims builds on the home worker or on macOS compute workers" do
      expect(build_workers("config/queue.home.yml")).to be_empty
      expect(build_workers("config/queue.compute.yml", capabilities: "os:macos")).to be_empty
    end

    it "keeps the dispatcher and its recovery on the always-running control plane, apart from the build queue" do
      expect(RuntimeImageBuildDispatchJob.new.queue_name).to eq("control_plane")
      expect(RuntimeImageBuildJob.new.queue_name).to eq("runtime_image_builds")
      expect(queues_for("config/queue.home.yml")[:regular]).to include("control_plane")
      expect(queues_for("config/queue.home.yml")[:regular]).not_to include("runtime_image_builds")

      recurring = YAML.safe_load(ERB.new(File.read(ROOT.join("config/recurring.yml"))).result, aliases: true).values.flat_map(&:values)
      dispatch = recurring.find { |entry| entry.is_a?(Hash) && entry["class"] == "RuntimeImageBuildDispatchJob" }
      expect(dispatch).to include("queue" => "control_plane")
    end

    it "leaves the recovery pass independent of the build queue so a saturated build pool cannot starve it" do
      expect(RuntimeImageBuildDispatchJob.new.queue_name).not_to eq(RuntimeImageBuildJob.new.queue_name)
      expect(RuntimeImageBuildDispatchJob.included_modules).to include(SkipIfPending)
    end
  end
end
