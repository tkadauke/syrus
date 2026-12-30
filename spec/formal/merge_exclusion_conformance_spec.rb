require "rails_helper"
require "ostruct"

# Conformance (formal/ORACLE.md): formal/fixtures/merge_exclusion.json is
# `lake exe syrus_oracle fixture merge_exclusion`
# (formal/SyrusModel/Oracle/BackfillH.lean). Each case names three writers of
# one landing branch in landing-start order -- two landing lanes and a hotfix
# sync publish, a promotion publish or an emergency land -- and a schedule of
# turns. The oracle says what each turn does under the merge lock and who holds
# the lock after it; its traces are proved free of a write between a lane's
# base check and its merge (MergeExclusion.lean).
#
# Every writer here is its real entry point running in its own Fiber:
# Steps::AutoMerge#call, Steps::HotfixSyncPublish#call,
# Steps::PromotionPublish#call and EmergencyLand::Lander.land. A writer pauses
# at the model's event boundaries: when it is refused the lock (the merge-lock
# poll's sleep), when its code first runs under the lock (`acquire`), at the
# lane's base check, and at its write (the lane's merge, the publish's push,
# the emergency land's merge). A writer's `release` is its entry point
# returning. Fibers replay every schedule deterministically in one thread; the
# holder after each turn is read from the active WorkUnitLock rows, never from
# the spec's own bookkeeping.
RSpec.describe "MergeExclusion model conformance" do
  cases = FormalConformance.cases("merge_exclusion")

  around do |example|
    # This example intentionally issues queries for every one of the model's
    # 27,552 turns. Formatting debug SQL and its binds does not contribute to
    # the conformance assertion and is a material fraction of its runtime.
    Rails.logger.silence { example.run }
  end

  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main", auto_merge_enabled: true)
  end
  let(:key) { "merge:repository:#{repository.id}" }
  let(:client) { instance_double(GithubClient) }
  let(:git) { instance_double(GitRunner) }
  let(:workspace) { instance_double(WorkflowWorkspace, setup: nil, branch_name: "syrus/publish", path: Pathname.new("/tmp/workspace")) }

  # Writer index of the handler or lander now running, and the event log.
  let(:recorder) { { events: [], current: nil } }

  def holder(writers, statement)
    # This runs after every one of the 27,552 model turns. Read the same
    # persisted lock state without constructing an Active Record relation and
    # result object for every observation.
    # The emergency writer's unit is created inside the lander, so it is
    # matched by the holding unit's kind; a lock held by any other unknown
    # unit must stay unattributed (nil) and fail the comparison.
    result = statement.execute(key)
    row = result.next
    work_unit_id = row&.fetch("work_unit_id")
    work_unit_kind = row&.fetch("kind")
    result.reset
    return nil unless work_unit_id

    work_unit_id = work_unit_id.to_i
    writers.index { |writer| writer[:unit_id] == work_unit_id } ||
      (work_unit_kind == "emergency_land" ? writers.index { |writer| writer[:kind] == "emergency_land" } : nil)
  end

  # Records one model event and pauses the writer until its next turn.
  def event!(name)
    recorder[:events] << [ recorder[:current], name ]
    Fiber.yield(name)
  end

  def started_at(index) = Time.zone.parse("2026-01-01 00:00") + index.hours

  def lane!(index)
    job = Factories.job(user: user, repository: repository, pr_number: 100 + index, branch_name: "syrus/issue-#{index}-1")
    workflow = Workflows::AutoMerge.instantiate(job: job)
    unit = attach_work_unit(workflow, state: "running")
    unit.update!(started_at: started_at(index))
    step = workflow.steps.last
    step.update_columns(state: "running")
    run = Run.create!(job: job, step: step, trigger_kind: "auto_merge")
    { kind: "lane", unit_id: unit.id, run_id: run.id }
  end

  def publish!(index, kind)
    job = Job.create!(user: user, repository: repository, kind: "direct", issue_number: nil, issue_title: "Publish #{index}")
    workflow_kind, step_kind, source = kind == "hotfix_sync_publish" ? %w[hotfix_sync hotfix_sync_publish release] : %w[promotion promotion_publish develop]
    workflow = WorkUnits::Launcher.instantiate(
      kind: workflow_kind, job: job,
      artifacts: { "#{workflow_kind}_source_branch" => source, "#{workflow_kind}_target_branch" => "main" }
    )
    workflow.work_unit.update!(started_at: started_at(index))
    step = workflow.steps.find_by!(kind: step_kind)
    step.update_columns(state: "running")
    run = Run.create!(job: job, step: step, trigger_kind: workflow_kind)
    { kind: kind, unit_id: workflow.work_unit.id, run_id: run.id }
  end

  def emergency!(index)
    chat = ChatSession.create!(user: user, repository: repository, mode: "coding", coding_checkout_branch: "syrus/emergency-#{index}")
    job = Factories.job(user: user, repository: repository, state: "coding", linked_chat_id: chat.id,
      branch_name: "syrus/emergency-#{index}", issue_title: "Fix the incident", pr_number: 900)
    stub_repository_history(repository, base: "main", head: job.branch_name, commits: [ { sha: "abc123" } ], merge_base_sha: "base")
    allow(client).to receive(:pull_request).with("acme/widgets", 900, bypass_cache: true).and_return(OpenStruct.new(
      mergeable: true,
      head: OpenStruct.new(sha: "headsha123", ref: job.branch_name, repo: OpenStruct.new(full_name: repository.slug)),
      base: OpenStruct.new(ref: "main")
    ))
    { kind: "emergency_land", job_id: job.id }
  end

  # The writer's whole entry point; returns when it has released the lock.
  def entry_point(writer)
    case writer[:kind]
    when "lane", "hotfix_sync_publish", "promotion_publish"
      handler = { "lane" => Steps::AutoMerge, "hotfix_sync_publish" => Steps::HotfixSyncPublish,
                  "promotion_publish" => Steps::PromotionPublish }.fetch(writer[:kind]).new(writer[:run])
      allow(handler).to receive(:sleep) { Fiber.yield(:blocked) }
      # Waiting is an asserted model event; persisting the same informational
      # Run log thousands of times is independent of merge-lock conformance.
      allow(handler).to receive(:log)
      if writer[:kind] == "lane"
        allow(handler).to receive_messages(waiting_for_parent_merge?: false, settle_transient_mergeability: nil)
        # The lane's landing sequence: the base check, then the merge.
        allow(handler).to receive(:land) do
          event!("acquire")
          event!("check")
          event!("write")
        end
      else
        allow(handler).to receive_messages(workspace: workspace, streaming_git: git)
      end
      handler.call
      writer[:run].step.update_columns(state: "succeeded")
    when "emergency_land"
      EmergencyLand::Lander.land(job: writer[:job], user: user, client: client,
        sleeper: ->(_) { Fiber.yield(:blocked) })
    end
  end

  before do
    # The 4,592 deterministic replays exercise merge-lock behavior, not plugin
    # enablement changes. Repository validation and event routing otherwise
    # rediscover the unchanged plugin manifests on every persisted transition.
    repository_configuration_registrations = PluginRepositoryConfiguration.send(:registrations_by_key)
    subscriber_lookup = Syrus::Events.method(:subscribers_for)
    event_subscribers = Hash.new { |cache, name| cache[name] = subscriber_lookup.call(name) }
    queue_lookup = Syrus::Events.method(:queue_for)
    subscriber_queues = Hash.new { |cache, provider| cache[provider] = queue_lookup.call(provider) }
    allow(PluginRepositoryConfiguration).to receive(:registrations_by_key)
      .and_return(repository_configuration_registrations)
    allow(Syrus::Events).to receive(:subscribers_for) do |name|
      event_subscribers[name.to_s]
    end
    allow(Syrus::Events).to receive(:queue_for) { |provider| subscriber_queues[provider] }

    Steps::MergeLockControl.merge_lock_wait = 1.hour
    Steps::MergeLockControl.merge_lock_poll = 1
    allow(Feature).to receive(:emergency_land_enabled?).and_return(true)
    allow(GithubClient).to receive(:for).and_return(client)
    allow(client).to receive(:access_token).and_return("token")
    allow(GithubAuthenticatedGit).to receive(:run) do |**_kwargs, &push|
      push.call("https://push.example/repo.git")
    end
    # Merge-lock conformance starts from an existing PR. PR creation has its
    # own coverage and repeating it for every schedule only exercises model
    # callbacks before the first lock event.
    expect(client).not_to receive(:create_pull_request)
    allow(client).to receive(:merge_pull_request) do
      event!("acquire")
      event!("write")
      OpenStruct.new(merged: true, sha: "mergedsha123")
    end
    allow(DeliveryPolicy).to receive(:for).and_call_original
    allow(DeliveryPolicy).to receive(:for).with(repository: repository).and_return(
      instance_double(DeliveryPolicy, hotfix_sync_mode: "auto", promotion_mode: "direct",
        requires_operator_approval_for_promotion?: false, job_landing_branch: "main")
    )
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).and_return("https://push.example/repo.git")
    allow(git).to receive(:run).with("push", "https://push.example/repo.git", "HEAD:refs/heads/main", chdir: "/tmp/workspace") do
      event!("acquire")
      event!("write")
    end
  end

  after do
    Steps::MergeLockControl.merge_lock_wait = nil
    Steps::MergeLockControl.merge_lock_poll = nil
  end

  def fresh_writer_template(writers)
    run_ids = writers.filter_map { |writer| writer[:run_id] }
    runs = Run.eager_load(step: { workflow: [ { job: :repository }, :work_unit ] }).where(id: run_ids).index_by(&:id)
    job_ids = writers.filter_map { |writer| writer[:job_id] }
    jobs = Job.eager_load(:repository).where(id: job_ids).index_by(&:id)
    Marshal.dump(writers.map do |writer|
      writer.merge(run: runs[writer[:run_id]], job: jobs[writer[:job_id]]).compact
    end)
  end

  def replay(writer_template, schedule, holder_statement)
    # Rollback restores the database after every schedule, but not attributes
    # cached by Active Record objects. Marshal the fully loaded graph once and
    # copy it per replay so every handler still receives isolated records
    # without rebuilding the same associations thousands of times.
    writers = Marshal.load(writer_template)

    recorder[:events].clear
    fibers = writers.each_with_index.map do |writer, index|
      Fiber.new do
        recorder[:current] = index
        entry_point(writer)
        recorder[:events] << [ index, "release" ]
        :done
      end
    end
    schedule.map do |index|
      before = recorder[:events].size
      recorder[:current] = index
      result = fibers.fetch(index).resume
      taken = recorder[:events][before..]
      expect(taken.map(&:first)).to all(eq(index))
      expect(taken.size).to be <= 1
      event = taken.empty? ? result.to_s : taken.first.last
      [ event, holder(writers, holder_statement) ]
    end
  end

  def with_replay_savepoint
    connection = ActiveRecord::Base.connection
    # Active Record's transaction manager and callbacks add bookkeeping to
    # every replay even though each one is deliberately discarded. A native
    # savepoint provides the same database isolation for this read-after-write
    # conformance check without changing the code exercised inside it.
    connection.execute("SAVEPOINT merge_exclusion_replay")
    yield
  ensure
    connection.execute("ROLLBACK TO SAVEPOINT merge_exclusion_replay")
    connection.execute("RELEASE SAVEPOINT merge_exclusion_replay")
  end

  it "covers every writer kind and every schedule of six turns" do
    writer_sets = %w[hotfix_sync_publish promotion_publish].flat_map do |kind|
      [ kind, "lane", "lane" ].permutation.to_a.uniq
    end
    writer_sets << %w[lane lane emergency_land]
    by_writers = cases.group_by { |row| row.fetch("writers") }
    writer_sets.each do |writers|
      traces = by_writers.fetch(writers)
      schedules = traces.pluck("schedule")
      expect(schedules.tally.select { |_, count| count > 1 }).to be_empty
      # Every prefix must have one continuation for each unfinished writer.
      6.times do |turn|
        traces.group_by { |row| row.fetch("schedule").take(turn) }.each do |prefix, rows|
          released = prefix.each_index.filter_map { |i| prefix[i] if rows.first.fetch("events")[i] == "release" }
          choices = rows.map { |row| row.fetch("schedule").fetch(turn) }.uniq
          expect(choices).to match_array(writers.each_index.to_a - released),
            "Missing or invalid next writer for #{writers.inspect} after #{prefix.inspect}"
        end
      end
      expect(schedules).to all(satisfy { |schedule| schedule.length == 6 })
    end
    expect(cases.flat_map { |c| c["events"] }.uniq).to match_array(%w[acquire blocked check write release])
    expect(cases).to all(include("valid" => true, "intruded" => false))
  end

  it "takes the model's turns for every writer combination under every schedule" do
    mismatches = []
    holder_statement = WorkUnitLock.connection.raw_connection.prepare(<<~SQL.squish)
      SELECT work_unit_locks.work_unit_id, work_units.kind FROM work_unit_locks
      INNER JOIN work_units ON work_units.id = work_unit_locks.work_unit_id
      WHERE work_unit_locks.released_at IS NULL AND work_unit_locks.lock_key = ?
      LIMIT 1
    SQL

    cases.group_by { |c| c["writers"] }.each do |writers, examples|
      # Keep each writer combination isolated while avoiding seven repetitions
      # of the identical global plugin/event setup in this spec's before hook.
      ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
        built = writers.each_with_index.map do |kind, index|
          case kind
          when "lane" then lane!(index)
          when "emergency_land" then emergency!(index)
          else publish!(index, kind)
          end
        end
        writer_template = fresh_writer_template(built)

        examples.each do |example|
          observed = nil
          with_replay_savepoint do
            observed = replay(writer_template, example["schedule"], holder_statement)
          end
          expected = example["events"].zip(example["holders"])
          mismatches << { writers:, schedule: example["schedule"], expected:, observed: } unless observed == expected
        end

        raise ActiveRecord::Rollback
      end
    end

    expect(mismatches.first(3)).to eq([])
  ensure
    holder_statement&.close
  end
end
