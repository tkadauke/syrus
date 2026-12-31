require "rails_helper"

RSpec.describe WorkUnit do
  def intent
    @intent ||= WorkIntent.create!(kind: "initial", state: "requested", scope_type: "job", scope_id: 123)
  end

  it "defaults blocked_details and exposes active/terminal predicates" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "blocked", scope_type: "job", scope_id: 123,
                                   blocked_reason: "auto_retry_backoff")

    expect(unit.blocked_details).to eq({})
    expect(unit).to be_active
    expect(unit).not_to be_terminal
  end

  # A provider-availability block is a deliberate wait only for a Step the
  # provider pause gates; a merge train's grader_collect was left queued
  # behind one for a day because the reconciler treated it as a wait.
  it "does not treat a provider-availability block as a wait for a step the pause does not hold" do
    unit = described_class.new(state: "blocked", blocked_reason: "provider_availability", blocked_until: 1.day.from_now)
    step = Step.new(kind: "grader_collect", workflow: Factories.job.latest_workflow)

    expect(unit.deliberate_wait_for?(step)).to be(false)

    expect(unit.deliberate_wait_for?(Step.new(kind: "implement"))).to be(true)

    unit.blocked_reason = "ci_repair_safety"
    expect(unit.deliberate_wait_for?(step)).to be(true)
  end

  it "validates state and blocked reason vocabularies" do
    unit = described_class.new(work_intent: intent, kind: "initial", state: "bogus", scope_type: "job",
                               blocked_reason: "mystery")

    expect(unit).not_to be_valid
    expect(unit.errors[:state]).to be_present
    expect(unit.errors[:blocked_reason]).to be_present
  end

  it "accepts typed scheduler block reasons" do
    expected_reasons = %w[
      admission_control
      provider_availability
      manual_pause
      main_branch_health
      dependency_failed
      dependency_approval_withdrawn
      stack_dependencies_not_ready
      stack_fan_in_base_unavailable
      job_not_ready_for_execution
      urgent_job_active
      epic_wide_workflow_active
      epic_sibling_implementation_active
      resource_safety
      ci_repair_safety
      ci_repair_disabled
      active_work_lock
      patient_rebase_waiting_for_active_workflow
      agent_cannot_proceed
      auto_retry_backoff
      no_capable_worker
      visual_diff_obsolete
      coworker_turn_in_flight
      preempted
    ]

    expect(described_class::BLOCKED_REASONS).to include(*expected_reasons)
    expect(described_class::BLOCKED_REASONS).to eq(described_class::BLOCKED_REASONS.uniq)

    described_class::BLOCKED_REASONS.each do |reason|
      unit = described_class.new(work_intent: intent, kind: "initial", state: "blocked", scope_type: "job", scope_id: 123,
                                 blocked_reason: reason)

      expect(unit).to be_valid, "expected #{reason.inspect} to be a valid WorkUnit blocked reason"
    end
  end

  it "splits dependency-wait reasons out of the pause-worthy reasons" do
    expect(described_class::BLOCKED_REASONS).to include(*described_class::DEPENDENCY_BLOCKED_REASONS)
    expect(described_class::DEPENDENCY_BLOCKED_REASONS).to include(
      "dependency_failed",
      "dependency_approval_withdrawn",
      "stack_dependencies_not_ready",
      "stack_fan_in_base_unavailable",
      "job_not_ready_for_execution"
    )

    expect(described_class::PAUSE_BLOCKED_REASONS & described_class::DEPENDENCY_BLOCKED_REASONS).to be_empty
  end

  it "restricts PAUSE_BLOCKED_REASONS to an explicit allowlist, not every non-dependency reason" do
    expect(described_class::PAUSE_BLOCKED_REASONS).to include("manual_pause", "provider_availability")
    expect(described_class::BLOCKED_REASONS).to include(*described_class::PAUSE_BLOCKED_REASONS)
    described_class::BLOCKED_REASONS.each do |reason|
      unit = described_class.new(state: "blocked", blocked_reason: reason)
      expect(unit.deliberate_wait?).to eq(described_class::PAUSE_BLOCKED_REASONS.include?(reason)), reason
    end

    non_pause_scheduling_reasons = described_class::BLOCKED_REASONS -
      described_class::DEPENDENCY_BLOCKED_REASONS -
      described_class::PAUSE_BLOCKED_REASONS

    expect(non_pause_scheduling_reasons).to include(
      "admission_control",
      "main_branch_health",
      "urgent_job_active",
      "epic_wide_workflow_active",
      "epic_sibling_implementation_active",
      "resource_safety",
      "ci_repair_safety",
      "ci_repair_disabled",
      "active_work_lock",
      "patient_rebase_waiting_for_active_workflow",
      "agent_cannot_proceed",
      "auto_retry_backoff",
      "no_capable_worker",
      "visual_diff_obsolete",
      "coworker_turn_in_flight",
      "preempted"
    )
  end

  it "resolves its work definition from kind" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

    expect(unit.definition).to be_a(WorkDefinitions::Initial)
  end

  it "truncates long preemption reasons to the persisted column length" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "running", scope_type: "job", scope_id: 123)
    unit.work_unit_locks.create!(lock_key: "job:123")

    unit.preempt!(reason: "x" * 200)

    expect(unit.reload).to be_cancelled
    expect(unit.preemption_reason.length).to eq(described_class::PREEMPTION_REASON_MAX_LENGTH)
    expect(unit.work_unit_locks.active).to be_empty
  end

  it "does not clobber an already-terminal unit when preemption races with completion" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "running", scope_type: "job", scope_id: 123)
    stale_unit = described_class.find(unit.id)

    unit.mark_terminal!("succeeded")
    finished_at = unit.reload.finished_at

    stale_unit.preempt!(reason: "superseded_by_newer_workflow")

    expect(unit.reload).to have_attributes(
      state: "succeeded",
      preemption_reason: nil,
      preempted_by_work_unit_id: nil,
      finished_at: finished_at
    )
  end

  it "sets active_dedup_key for an active, lock-conflicts-enforced kind" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

    expect(unit.active_dedup_key).to eq("job:123:initial")
  end

  it "does not raise or set active_dedup_key when the kind belongs to a disabled/unregistered plugin" do
    # a WorkUnit's kind can belong to a plugin disabled after
    # the unit was created (WorkDefinitions.for raises UnknownKind).
    # sync_active_dedup_key runs on every save, so it must degrade to
    # "not enforced" instead of raising — mirroring every other
    # definition.* call site on WorkUnit (reconciler.rb, repair_executor.rb,
    # run_job.rb, etc.) that already rescues WorkDefinitions::UnknownKind.
    orphan_intent = WorkIntent.create!(kind: "totally_bogus_kind", state: "requested", scope_type: "job", scope_id: 456)

    unit = nil
    expect {
      unit = described_class.create!(work_intent: orphan_intent, kind: "totally_bogus_kind", state: "queued", scope_type: "job", scope_id: 456)
    }.not_to raise_error

    expect(unit.active_dedup_key).to be_nil
    expect { unit.mark_terminal!("cancelled") }.not_to raise_error
  end

  it "can point at a child validation unit without changing the parent attempt" do
    parent = described_class.create!(work_intent: intent, kind: "auto_merge", state: "running", scope_type: "job", scope_id: 123)
    child = described_class.create!(work_intent: intent, kind: "landing_validation", state: "queued", scope_type: "job",
                                    scope_id: 123, parent_work_unit: parent)

    expect(parent.child_work_units).to contain_exactly(child)
  end

  it "blocks and unblocks with typed runtime reason details" do
    user = Factories.user
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

    unit.block!(
      reason: "admission_control",
      blocked_until: 5.minutes.from_now,
      details: { "available_slots" => 0 },
      user: user
    )

    expect(unit).to have_attributes(state: "blocked", blocked_reason: "admission_control", blocked_by_user: user)
    expect(unit.blocked_details).to include("available_slots" => 0)

    unit.unblock!

    expect(unit).to have_attributes(state: "queued", blocked_reason: nil, blocked_until: nil, blocked_by_user: nil)
    expect(unit.blocked_details).to eq({})
  end

  it "marks running and terminal lifecycle states" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "blocked", scope_type: "job", scope_id: 123,
                                   blocked_reason: "manual_pause", blocked_details: { "operator" => true })
    lock = unit.work_unit_locks.create!(lock_key: "job:123")

    unit.mark_running!
    expect(unit).to have_attributes(state: "running", blocked_reason: nil, finished_at: nil)
    expect(unit.started_at).to be_present

    unit.mark_terminal!("succeeded")
    expect(unit).to have_attributes(state: "succeeded")
    expect(unit.finished_at).to be_present
    expect(lock.reload).not_to be_active
  end

  it "rejects non-terminal states through mark_terminal!" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

    expect {
      unit.mark_terminal!("running")
    }.to raise_error(ArgumentError)
  end

  describe "landing slot release on externally cleared blocks" do
    # Regression: an auto_merge blocked on `no_capable_worker` -- a macOS queue
    # with no macOS worker in the fleet -- kept holding
    # `landing:repository:<id>`. `blocked` is an active ownership state, so it
    # reported itself as the repository's landing in progress and every other
    # approved Job stopped landing, indefinitely, with nothing marked failed.
    it "surrenders the landing slot when blocked on a reason only an operator can clear" do
      unit = described_class.create!(work_intent: intent, kind: "auto_merge", state: "running",
                                     scope_type: "job", scope_id: 123)
      landing = unit.work_unit_locks.create!(lock_key: "landing:repository:7")
      job_lock = unit.work_unit_locks.create!(lock_key: "job:123")

      unit.block!(reason: "no_capable_worker")

      expect(landing.reload.released_at).to be_present
      # The job mutex stays: it stops a second attempt at this same work, which
      # is still correct while the unit is parked.
      expect(job_lock.reload.released_at).to be_nil
    end

    # A started landing whose repair agent reports it cannot proceed blocks its
    # unit on `agent_cannot_proceed` (Workflows::LifecyclePropagation#blocked!).
    # That clears only when a person or the agent acts, never by waiting -- the
    # same class as no_capable_worker -- but it was not in the allowlist, so the
    # unit kept `landing:repository:<id>` and every other landing in the
    # repository waited behind a Job nobody was working on.
    it "surrenders the landing slot when a started landing's agent cannot proceed" do
      unit = described_class.create!(work_intent: intent, kind: "auto_merge", state: "running",
                                     scope_type: "job", scope_id: 123)
      landing = unit.work_unit_locks.create!(lock_key: "landing:repository:7")
      job_lock = unit.work_unit_locks.create!(lock_key: "job:123")

      unit.block!(reason: "agent_cannot_proceed")

      expect(landing.reload.released_at).to be_present
      expect(job_lock.reload.released_at).to be_nil
    end

    # NY27 (decided A): a manual pause clears only when a person unpauses, so a
    # started landing paused by hand gives the repository's landing slot back,
    # like the other operator-cleared reasons. Before, the slot stayed with a
    # Job nobody was working on and every other landing in the repository
    # waited behind it.
    it "surrenders the landing slot when a started landing is paused by hand" do
      repository = Factories.repository
      job = Factories.job_record(user: repository.user, repository: repository, state: "landing")
      workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
      unit = workflow.work_unit
      landing = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:%")
      other_locks = unit.work_unit_locks.active.where.not(id: landing.id).to_a
      Run.create!(job: job, step: workflow.first_step, trigger_kind: workflow.trigger_kind, state: "queued")

      unit.block!(reason: "manual_pause")

      expect(landing.reload).not_to be_active
      expect(other_locks.map { |lock| lock.reload.active? }).to all(be(true))
    end

    # NY49 (decided A): a started landing whose agent's provider is out -- an
    # auth failure, or a usage limit with no reset time -- waits on an outside
    # event, like a capable worker returning. It used to keep the repository's
    # landing slot for the whole outage, so every other landing in the
    # repository waited behind it, including landings that need no agent.
    it "surrenders the landing slot when a started landing is blocked on its agent provider" do
      unit = described_class.create!(work_intent: intent, kind: "auto_merge", state: "running",
                                     scope_type: "job", scope_id: 123)
      landing = unit.work_unit_locks.create!(lock_key: "landing:repository:7")
      job_lock = unit.work_unit_locks.create!(lock_key: "job:123")

      unit.block!(reason: "provider_availability")

      expect(landing.reload.released_at).to be_present
      expect(job_lock.reload.released_at).to be_nil
    end

    it "keeps the landing slot for reasons that clear on their own" do
      unit = described_class.create!(work_intent: intent, kind: "auto_merge", state: "running",
                                     scope_type: "job", scope_id: 123)
      landing = unit.work_unit_locks.create!(lock_key: "landing:repository:7")

      unit.block!(reason: "auto_retry_backoff")

      # Releasing here would let a later landing cut ahead of work that is
      # genuinely about to run.
      expect(landing.reload.released_at).to be_nil
    end

    it "surrenders only the landing slot when queued landing work is urgent-blocked before its first Run" do
      repository = Factories.repository
      job = Factories.job_record(user: repository.user, repository: repository, state: "landing")
      workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
      unit = workflow.work_unit
      landing = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:%")
      other_locks = unit.work_unit_locks.active.where.not(id: landing.id).to_a

      unit.block!(reason: "urgent_job_active")

      expect(landing.reload).not_to be_active
      expect(other_locks.map { |lock| lock.reload.active? }).to all(be(true))
    end

    # NY7 (decided A): any block before the first Run surrenders the slot. A
    # manual pause of a Job whose landing had not started held the slot for
    # the whole repository until someone unpaused it
    # (PrestartSlot.today_starves_on_manual_pause).
    %w[manual_pause provider_availability admission_control main_branch_health].each do |reason|
      it "surrenders the landing slot when queued landing work is blocked for #{reason} before its first Run" do
        repository = Factories.repository
        job = Factories.job_record(user: repository.user, repository: repository, state: "landing")
        workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
        unit = workflow.work_unit
        landing = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:%")
        other_locks = unit.work_unit_locks.active.where.not(id: landing.id).to_a

        unit.block!(reason: reason)

        expect(landing.reload).not_to be_active
        expect(other_locks.map { |lock| lock.reload.active? }).to all(be(true))
      end
    end

    it "keeps the landing slot when urgent blocking is projected after a Run exists" do
      repository = Factories.repository
      job = Factories.job_record(user: repository.user, repository: repository, state: "landing")
      workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
      unit = workflow.work_unit
      landing = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:%")
      Run.create!(job: job, step: workflow.first_step, trigger_kind: workflow.trigger_kind, state: "queued")

      unit.block!(reason: "urgent_job_active")

      expect(landing.reload).to be_active
    end

    it "reacquires a surrendered landing slot before unblocking queued work" do
      repository = Factories.repository
      job = Factories.job_record(user: repository.user, repository: repository, state: "landing")
      workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
      unit = workflow.work_unit
      original_landing_lock = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:%")
      unit.block!(reason: "urgent_job_active")

      unit.resume_for_workflow!

      expect(unit.reload).to be_queued
      expect(original_landing_lock.reload).not_to be_active
      expect(unit.work_unit_locks.active.where(lock_key: original_landing_lock.lock_key)).to exist
      expect(workflow.first_step.runs).to be_empty
    end

    # Regression: a caller held a copy of a blocked unit, then waited on a
    # lock while the unit was cancelled with its Workflow. Resuming from that
    # copy put the cancelled unit back to running under a cancelled parent.
    [ "running", "queued" ].each do |workflow_state|
      it "leaves a unit cancelled while the caller's copy was blocked ended (workflow #{workflow_state})" do
        repository = Factories.repository
        job = Factories.job_record(user: repository.user, repository: repository, state: "landing")
        workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
        workflow.update_columns(state: workflow_state)
        unit = workflow.work_unit
        unit.block!(reason: "urgent_job_active")
        stale = described_class.find(unit.id)

        described_class.find(unit.id).preempt!(reason: "terminal_parent_work_unit")
        stale.resume_for_workflow!

        expect(unit.reload).to be_cancelled
        expect(unit.finished_at).to be_present
        expect(unit.work_unit_locks.active).to be_empty
      end
    end
  end

  # A terminal unit and its intent end together or not at all. The intent sync
  # used to run after the unit's transaction had committed, so an exception
  # or a crash in between left a finished unit with an open intent, the state
  # the reconciler's three unit/intent agreement classifiers repair
  # (coverage item unit-intent-outcome-agreement).
  describe "terminal intent sync is part of the terminal transition" do
    def running_unit
      described_class.create!(work_intent: intent, kind: "initial", state: "running", scope_type: "job", scope_id: 123)
    end

    before do
      allow(WorkIntents::TerminalUnitSync).to receive(:call).and_raise(ActiveRecord::LockWaitTimeout, "intent row locked")
    end

    it "does not commit mark_terminal! when the intent sync fails" do
      unit = running_unit

      expect { unit.mark_terminal!("succeeded") }.to raise_error(ActiveRecord::LockWaitTimeout)

      expect(unit.reload).to be_running
    end

    it "does not commit preempt! when the intent sync fails" do
      unit = running_unit

      expect { unit.preempt!(reason: "job_closed") }.to raise_error(ActiveRecord::LockWaitTimeout)

      expect(unit.reload).to be_running
    end
  end

  # LandingValidationPrefetcher starts a landing_validation child under a
  # landing unit to validate the next landing on top of this one. If the
  # parent ends without landing, that prediction is void, but nothing ended
  # the child: it kept running until a reconciler pass cancelled it. In
  # production a deferred auto_merge (GitHub "merge already in progress") was
  # cancelled and relaunched three times in three minutes, orphaning a child
  # each time. A parent that did not land now ends its children with it; a
  # landed parent keeps its validation prefetch, which the next landing reuses.
  describe "children of a parent that ends without landing" do
    let_it_be(:target) { Factories.job_record }

    def unit_with_validation_child
      parent_intent = WorkIntent.create!(kind: "auto_merge", state: "requested", repository: target.repository,
                                         scope_type: "job", scope_id: target.id, actor: target.user, source_type: "spec")
      parent = described_class.create!(work_intent: parent_intent, kind: "auto_merge", state: "running",
                                       repository: target.repository, scope_type: "job", scope_id: target.id)
      child_intent = WorkIntent.create!(kind: "landing_validation", state: "requested", repository: target.repository,
                                        scope_type: "job", scope_id: target.id, actor: target.user, source_type: "spec")
      child_workflow = Workflow.create!(job: target, trigger_kind: "landing_validation", state: "running")
      child = described_class.create!(work_intent: child_intent, kind: "landing_validation", state: "running",
                                      repository: target.repository, scope_type: "job", scope_id: target.id,
                                      workflow: child_workflow, parent_work_unit: parent)
      child.work_unit_members.create!(job: target, role: "primary")
      [ parent, child, child_workflow ]
    end

    it "cancels an active child and its Workflow when the parent is cancelled" do
      parent, child, child_workflow = unit_with_validation_child

      parent.mark_terminal!("cancelled")

      expect(child.reload).to be_cancelled
      expect(child_workflow.reload).to be_cancelled
    end

    it "cancels an active child when the parent is preempted" do
      parent, child, child_workflow = unit_with_validation_child

      parent.preempt!(reason: "job_closed")

      expect(child.reload).to be_cancelled
      expect(child_workflow.reload).to be_cancelled
    end

    it "leaves a landed parent's validation prefetch running" do
      parent, child, child_workflow = unit_with_validation_child

      parent.mark_terminal!("succeeded")

      expect(child.reload).to be_running
      expect(child_workflow.reload).to be_running
    end
  end

  describe "blocked_at" do
    # `blocked since` used to be read off updated_at, which every re-check
    # bumped: main-branch health re-polls every five minutes, so a block in
    # force for thirteen hours reported five minutes and no staleness
    # heuristic keyed on it could ever fire.
    it "keeps the original timestamp when the same reason is re-applied" do
      unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

      unit.block!(reason: "main_branch_health", blocked_until: 5.minutes.from_now)
      first = unit.reload.blocked_at
      expect(first).to be_present

      travel_to(20.minutes.from_now) do
        unit.block!(reason: "main_branch_health", blocked_until: 5.minutes.from_now)
      end

      expect(unit.reload.blocked_at).to be_within(1.second).of(first)
      expect(unit.updated_at).to be > first
    end

    it "starts a new episode when the reason changes" do
      unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

      unit.block!(reason: "main_branch_health")
      first = unit.reload.blocked_at

      travel_to(20.minutes.from_now) do
        unit.block!(reason: "admission_control")
        expect(unit.reload.blocked_at).to be > first
      end
    end

    it "clears on unblock, run and terminal transitions" do
      unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

      unit.block!(reason: "main_branch_health")
      expect(unit.reload.blocked_at).to be_present

      unit.unblock!
      expect(unit.reload.blocked_at).to be_nil

      unit.block!(reason: "admission_control")
      unit.mark_running!
      expect(unit.reload.blocked_at).to be_nil
    end
  end

  it "records manual pause intent separately from blocked state" do
    unit = described_class.create!(work_intent: intent, kind: "initial", state: "queued", scope_type: "job", scope_id: 123)

    unit.request_pause!
    expect(unit.reload.pause_requested).to be true

    unit.clear_pause!
    expect(unit.reload.pause_requested).to be false
  end

  # A uniqueness violation followed by "no owner" means the previous owner
  # released the key between our insert and the lookup: the key is free and we
  # hold nothing. Treating that as success let the unit run without its lock.
  # formal/SyrusModel/LockAcquire.lean.
  it "acquires its runtime lock when the previous owner released it mid-insert" do
    job = Factories.job_record(state: "queued")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    unit = workflow.work_unit
    unit.work_unit_locks.active.find_each(&:release!)
    attempts = 0
    allow_any_instance_of(WorkUnitLock).to receive(:save!).and_wrap_original do |original, *args, **kwargs|
      attempts += 1
      raise ActiveRecord::RecordNotUnique, "Duplicate entry for active_lock_key" if attempts == 1

      original.call(*args, **kwargs)
    end

    unit.mark_running!

    expect(unit.reload).to be_running
    expect(unit.work_unit_locks.active.pluck(:lock_key)).to include("job:#{job.id}")
  end
end
