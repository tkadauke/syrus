require "rails_helper"

RSpec.describe App::LandingLanesPayload do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true, landing_concurrency: 2) }

  def approved_job(number)
    Factories.job_record(
      user:, repository:, issue_number: number, pr_number: number, state: "implemented"
    ).tap do |job|
      job.approve!(via: "github_review")
      job.update!(approved_at: number.minutes.ago, github_mergeable_state: "clean", mergeability_checked_at: Time.current)
    end
  end

  def payload(now: Time.current)
    described_class.call(
      repositories: Repository.where(id: repository.id), jobs: Job.where(repository_id: repository.id),
      epics: Epic.accessible_to(user), now:
    )
  end

  it "reports configured slots including empty capacity and the approved backlog in landing order" do
    landing, second = approved_job(3), approved_job(2)
    waiting = approved_job(1)
    LandingQueueProcessor.call

    result = payload
    repo = result.fetch(:repositories).sole

    expect(result.fetch(:estimate_kind)).to eq("best_case")
    expect(repo).to include(landing_concurrency: 2, busy_lane_count: 2)
    expect(repo.fetch(:lanes).map { |lane| lane.fetch(:empty) }).to eq([ false, false ])

    # Free one lane so its configured empty slot remains visible and put a Job
    # back in the approved queue.
    second.workflows.last.work_unit.release_landing_locks!
    second.workflows.last.work_unit.update!(state: "succeeded")
    second.update!(state: "closed")
    repo = payload.fetch(:repositories).sole
    expect(repo).to include(busy_lane_count: 1)
    expect(repo.fetch(:lanes).map { |lane| lane.fetch(:empty) }).to eq([ false, true ])
    expect(repo.fetch(:approved_backlog)).to include(
      include(id: waiting.id, slug: waiting.slug, app_path: "/jobs/#{waiting.id}")
    )
    expect(repo.fetch(:lanes).first.dig(:anchor_job, :id)).to eq(landing.id)
  end

  # Regression: an Epic merge train's workflow lives on its last member while
  # the unit's primary member is its first; the lane named the primary, whose
  # Job page showed only an unrelated cancelled workflow.
  it "anchors a lane on the Job that owns the landing workflow, not the unit's primary member" do
    landing = approved_job(3)
    LandingQueueProcessor.call
    epic = Factories.epic(user:, repository:, number: 812)
    landing.update!(epic:)
    unit = landing.workflows.last.work_unit
    lock = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:%")
    lock.update!(acquired_at: 12.minutes.ago)
    first_member = Factories.job_record(user:, repository:, issue_number: 9, pr_number: 9, state: "landing")
    unit.work_unit_members.find_by!(job: landing).update!(role: "member")
    unit.work_unit_members.create!(job: first_member, role: "primary")

    lane = payload.fetch(:repositories).sole.fetch(:lanes).first

    expect(lane.fetch(:epic)).to include(number: epic.number, slug: epic.slug, app_path: "/epics/#{epic.id}")
    expect(lane.fetch(:started_at)).to eq(lock.acquired_at.iso8601)
    expect(lane.dig(:anchor_job, :id)).to eq(landing.id)
    expect(lane.dig(:workflow, :app_path)).to start_with("/jobs/#{landing.id}?")
    expect(lane.fetch(:member_jobs).map { |job| job.fetch(:id) }).to eq([ first_member.id ])
  end

  it "reports lanes per landing branch and omits branches without an active landing" do
    default_landing, release_landing = approved_job(3), approved_job(2)
    LandingQueueProcessor.call
    release_unit = release_landing.workflows.last.work_unit
    release_unit.work_unit_locks.active.where("lock_key LIKE ?", "landing:%").find_each do |lock|
      lock.update!(lock_key: "landing:repository:#{repository.id}:branch:release")
    end
    finished = WorkUnit.create!(kind: release_unit.kind, state: "succeeded", scope_type: release_unit.scope_type,
      scope_id: release_unit.scope_id, work_intent: release_unit.work_intent)
    finished.work_unit_locks.create!(lock_key: "landing:repository:#{repository.id}:branch:hotfix", released_at: Time.current)

    repo = payload.fetch(:repositories).sole

    expect(repo).to include(default_branch: repository.default_branch, busy_lane_count: 2)
    expect(repo.fetch(:lanes).map { |lane| lane.fetch(:empty) }).to eq([ false, true ])
    expect(repo.fetch(:lanes).first.dig(:anchor_job, :id)).to eq(default_landing.id)
    expect(repo.fetch(:additional_branches).map { |section| section.fetch(:branch) }).to eq([ "release" ])
    release = repo.fetch(:additional_branches).sole
    expect(release).to include(busy_lane_count: 1)
    expect(release.fetch(:lanes).map { |lane| lane.fetch(:empty) }).to eq([ false, true ])
    expect(release.fetch(:lanes).first.dig(:anchor_job, :id)).to eq(release_landing.id)
  end

  it "detects repair rounds, rebasing, and multisect sub-lanes" do
    job = approved_job(1)
    LandingQueueProcessor.call
    workflow = job.workflows.last
    workflow.steps.update_all(state: "succeeded")
    rebase = Step.create!(workflow:, kind: "merge_train_rebase", state: "running", position: 100, iteration: 2)
    Step.create!(
      workflow:, kind: "merge_train_multisect_evaluate", state: "queued", position: 101, iteration: 2,
      details: { "role" => "section", "round" => 3 }
    )

    lane = payload.fetch(:repositories).sole.fetch(:lanes).first
    expect(lane).to include(phase: "reconcile", repair_round: 1, rebasing: true)
    expect(lane.dig(:multisect, :sub_lanes)).to include(include(role: "section", round: 3, state: "queued"))
    expect(rebase).to be_running
  end

  # Regression: runtime history ranked every passed conclusion with a
  # ROW_NUMBER() window, ~4s per landing-lanes load on production. It now reads
  # only each grader's most recent HISTORY_LIMIT rows through the index.
  it "estimates from only the most recent passed runs of each grader, read through bounded queries" do
    job = approved_job(1)
    LandingQueueProcessor.call
    workflow = job.workflows.last
    workflow.steps.update_all(state: "succeeded")
    now = Time.current
    step = Step.create!(workflow:, kind: "grader", state: "running", position: 100, started_at: now - 10,
      details: { "name" => "slow", "timeout_minutes" => 10 })
    GraderConclusion.create!(repository:, job:, workflow:, step:, commit_sha: "old", grader_fingerprint: "old",
      grader_name: "slow", status: "passed", duration_s: 9_000.0, checked_at: now - 1.day, created_at: now - 1.day)
    described_class::HISTORY_LIMIT.times do |index|
      GraderConclusion.create!(repository:, job:, workflow:, step:, commit_sha: "c#{index}", grader_fingerprint: "f#{index}",
        grader_name: "slow", status: "passed", duration_s: 100.0, checked_at: now - index.minutes, created_at: now - index.minutes)
    end

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("grader_conclusions") }
    lane = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      payload(now:).fetch(:repositories).sole.fetch(:lanes).first
    end

    expect(lane.fetch(:graders).index_by { |grader| grader.fetch(:name) }.dig("slow", :expected_seconds)).to eq(100.0)
    expect(queries.grep(/FROM \(SELECT .*grader_conclusions/im).sole).to include("LIMIT")
    expect(queries.join).not_to include("ROW_NUMBER")
  end

  it "weights grading by expected runtime and uses history before the timeout fallback" do
    job = approved_job(1)
    LandingQueueProcessor.call
    workflow = job.workflows.last
    workflow.steps.update_all(state: "succeeded")
    now = Time.current
    fast = Step.create!(workflow:, kind: "grader", state: "succeeded", position: 100, started_at: now - 20, finished_at: now - 10,
      details: { "name" => "fast", "timeout_minutes" => 2 })
    slow = Step.create!(workflow:, kind: "grader", state: "running", position: 101, started_at: now - 50,
      details: { "name" => "slow", "timeout_minutes" => 10 })
    [ 80.0, 120.0, 100.0 ].each_with_index do |duration, index|
      GraderConclusion.create!(repository:, job:, workflow:, step: slow, commit_sha: "a#{index}", grader_fingerprint: "f#{index}",
        grader_name: "slow", status: "passed", duration_s: duration, checked_at: now - index.minutes)
    end

    lane = payload(now:).fetch(:repositories).sole.fetch(:lanes).first
    graders = lane.fetch(:graders).index_by { |grader| grader.fetch(:name) }
    expect(graders.dig("slow", :expected_seconds)).to eq(100.0)
    expect(graders.dig("slow", :progress)).to eq(0.5)
    expect(graders.dig("fast", :expected_seconds)).to eq(60.0)
    expect(lane.fetch(:best_case_remaining_seconds)).to eq(80) # 50s grader + collect/land tail.
    expect(lane.fetch(:progress)).to be_between(0.0, 1.0)
    expect(fast).to be_succeeded
  end

  it "reports carried graders but excludes them from a repair round denominator" do
    job = approved_job(1)
    LandingQueueProcessor.call
    workflow = job.workflows.last
    workflow.steps.update_all(state: "succeeded")
    workflow.set_artifact!(Steps::GraderFanout::CARRIED_FORWARD_ARTIFACT_KEY, [ { "name" => "carried" } ])
    Step.create!(workflow:, kind: "grader", state: "running", position: 100, iteration: 2, started_at: Time.current,
      details: { "name" => "rerun", "timeout_minutes" => 2 })

    lane = payload.fetch(:repositories).sole.fetch(:lanes).first
    expect(lane.fetch(:graders)).to include(include(name: "carried", carried: true, expected_seconds: 0.0))
    expect(lane.fetch(:repair_round)).to eq(1)
    expect(lane.fetch(:best_case_remaining_seconds)).to be <= 90
  end

  it "batch-loads lane units and grader runtime history" do
    first, second = approved_job(2), approved_job(1)
    LandingQueueProcessor.call
    [ first, second ].each_with_index do |job, index|
      workflow = job.workflows.last
      workflow.steps.update_all(state: "succeeded")
      Step.create!(
        workflow:, kind: "grader", state: "running", position: 100,
        details: { "name" => "grader-#{index}", "timeout_minutes" => 2 }
      )
    end

    queries = []
    subscriber = ->(_name, _started, _finished, _id, event) do
      queries << event[:sql] unless event[:name] == "SCHEMA" || event[:cached]
    end
    lanes = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      payload.fetch(:repositories).sole.fetch(:lanes)
    end
    expect(lanes.flat_map { |lane| lane.fetch(:graders).pluck(:name) }).to contain_exactly("grader-0", "grader-1")

    # Allow an owner lookup and a deeper preload, but no additional batch per lane.
    unit_batch_queries = queries.grep(/FROM ["`]?work_units["`]?.*WHERE ["`]?work_units["`]?\.["`]?id["`]? IN/im)
    expect(unit_batch_queries.size).to be <= 2
    expect(queries.grep(/FROM \(SELECT .*grader_conclusions/im).size).to be <= 1
  end

  # Regression: a production landing-lanes load issued ~2,100 statements and
  # took 6-9 s. The backlog computed every unit's transitive blockers and
  # blockage it never shows (~20 statements per approved Job), each lane step's
  # details were read one step at a time, and every possible lane key was
  # looked up on its own.
  it "keeps the statement count flat as the backlog, steps and lanes grow" do
    landing = approved_job(9)
    LandingQueueProcessor.call
    workflow = landing.workflows.last
    workflow.steps.update_all(state: "succeeded")
    3.times do |index|
      Step.create!(workflow:, kind: "grader", state: "running", position: 100 + index,
        details: { "name" => "grader-#{index}", "timeout_minutes" => 2 })
    end
    blocker = Factories.job_record(user:, repository:, issue_number: 50, pr_number: 50, state: "implemented")
    measure = lambda do |numbers|
      numbers.each do |number|
        waiting = approved_job(number)
        JobDependency.create!(job: waiting, depends_on_job: blocker, source: "manual")
      end
      queries = []
      subscriber = lambda do |*, event|
        queries << event[:sql] unless event[:name] == "SCHEMA" || event[:cached]
      end
      backlog = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        payload.fetch(:repositories).sole.fetch(:approved_backlog)
      end
      expect(backlog.pluck(:position)).to eq((1..numbers.last).to_a)
      queries
    end

    small = measure.call(1..2)
    3.times do |index|
      Step.create!(workflow:, kind: "grader", state: "running", position: 110 + index,
        details: { "name" => "extra-#{index}", "timeout_minutes" => 2 })
    end
    repository.update!(landing_concurrency: 4)
    large = measure.call(3..6)

    expect(large.grep(/FROM ["`]?step_detail_values["`]?/i).size).to be <= 1
    locks = /FROM ["`]?work_unit_locks["`]?.*lock_key/im
    expect(large.grep(locks).size).to be <= small.grep(locks).size
    # Each backlog job can still check its own merge-train membership.
    # All other reads should stay flat, including dependency and lane lookups.
    membership = /FROM ["`]?merge_train_members["`]?/i
    expect(large.grep(membership).size).to be <= 6
    expect(large.grep_v(membership).size).to be <= small.grep_v(membership).size
    # Keep the formerly multi-second page below 60 statements, allowing roughly
    # twenty extra reads over the batched page for fixed-cost metadata.
    expect(large.size).to be < 60
  end
end
