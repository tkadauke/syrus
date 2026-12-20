require "rails_helper"

RSpec.describe "Coworker scheduled tasks" do
  include ActiveJob::TestHelper

  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(
      owner_user: owner, name: "Maya", handle: "maya-schedules",
      workspace_repo: repository.remote_url
    )
  end

  before do
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
  end

  def task(**attributes)
    ScheduledTasks::Task.create!({
      user: owner, repository: repository, coworker_id: coworker.id,
      name: "Morning briefing", prompt: "Prepare my briefing.", kind: "cron",
      schedule_input: "Every day at 9:00 AM", pr_pileup_policy: "skip",
      auto_approve_mode: "never"
    }.merge(attributes))
  end

  def allow_schedule_tool
    definition = Coworkers::ChatToolSet.tool_definitions(tier: :essential)
      .find { |item| item[:name] == "manage_coworker_schedule" }
    descriptor = Syrus::Host::CapabilityDescriptor.for_plugin_definition(definition)
    PermissionRule.create!(
      owner_user: owner, created_by_user: owner, updated_by_user: owner,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s,
      subject_role_keys: [], capability: descriptor.capability, operation: descriptor.operation,
      resource_type: descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {},
      policy: "allow", policy_layer: "agent", source: "operator", provenance: {}
    )
  end

  def perform_poll
    perform_enqueued_jobs(only: ScheduledTasks::FireDueTaskJob) do
      PollScheduledTasksJob.perform_now
    end
  end

  it "fires a coworker Job and coworker workflow without PR behaviors" do
    scheduled_task = task
    workflow = instance_double(Workflow)
    allow(WorkUnits::Launcher).to receive(:instantiate).with(kind: "coworker_run", job: instance_of(Job)).and_return(workflow)
    allow(WorkUnits::Launcher).to receive(:start!).with(workflow, prompt: scheduled_task.prompt)

    result = ScheduledTasks::Fire.new(scheduled_task).call

    expect(result).to be_fired
    expect(result.job).to have_attributes(
      kind: "coworker_task", origin: "coworkers", origin_id: coworker.id.to_s,
      scheduled_task_id: scheduled_task.id, repository_id: repository.id
    )
    expect(ScheduledTasks::FireHandlers.for(scheduled_task).applicable_behaviors).to be_empty
  end

  it "does not create a Job when an archived coworker's claimed schedule fires" do
    scheduled_task = task
    coworker.update!(state: "archived")

    expect {
      Coworkers::ScheduledTaskFireHandler.new(scheduled_task).fire!(now: Time.current)
    }.not_to change(Job, :count)
  end

  it "applies the shared one-hour minimum interval" do
    too_frequent = ScheduledTasks::Task.new(
      user: owner, repository: repository, coworker_id: coworker.id,
      name: "Too frequent", prompt: "Brief me.", kind: "cron",
      schedule_input: "*/30 * * * *", pr_pileup_policy: "skip", auto_approve_mode: "never"
    )

    expect(too_frequent).not_to be_valid
    expect(too_frequent.errors[:schedule_input].join).to match(/hour/i)
  end

  it "auto-pauses without firing when workspace write access is missing" do
    scheduled_task = task
    repository.repository_memberships.where(user: owner).delete_all
    allow(RepositoryPolicy).to receive(:new).with(owner, repository).and_return(instance_double(RepositoryPolicy, write?: false))

    result = ScheduledTasks::Fire.new(scheduled_task).call

    expect(result).to have_attributes(skipped: true, reason: "repository_write_access_required", job: nil)
    expect(scheduled_task.reload).to be_auto_paused
  end

  it "removes schedules when their plugin-owned coworker is cleaned up" do
    scheduled_task = task

    coworker.destroy!

    expect(ScheduledTasks::Task.where(id: scheduled_task.id)).to be_empty
  end

  it "reconciles exactly one code-owned journaling schedule and recreates it" do
    first = Coworkers::SystemSchedules.reconcile!(coworker)
    second = Coworkers::SystemSchedules.reconcile!(coworker)

    expect(second).to eq(first)
    expect(first).to have_attributes(system_key: "journaling", name: "Journaling", kind: "cron", after_run: "quiet")
    expect(first.prompt).to be_nil
    first.delete

    expect { Coworkers::SystemSchedules.reconcile!(coworker) }
      .to change { coworker.schedules.where(system_key: "journaling").count }.from(0).to(1)
  end

  it "re-arms an auto-paused journaling schedule without resuming an owner-paused schedule" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(state: "auto_paused", consecutive_failure_count: 3)

    expect(Coworkers::SystemSchedules.reconcile!(coworker)).to have_attributes(
      state: "scheduled", consecutive_failure_count: 0
    )

    journaling.update_columns(state: "paused")
    expect(Coworkers::SystemSchedules.reconcile!(coworker)).to be_paused
  end

  it "uses the owner's general time zone instead of approval delivery preferences" do
    coworker.owner_user.update!(time_zone: "Europe/Berlin", approval_delivery_preferences: { "time_zone" => "America/Los_Angeles" })

    expect(Coworkers::SystemSchedules.reconcile!(coworker).schedule_timezone).to eq("Europe/Berlin")
  end

  it "rejects deletion and system-owned edits but permits pause and resume" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)

    expect { journaling.soft_delete! }.to raise_error(ActiveRecord::RecordInvalid, /System schedules cannot be deleted/)
    expect { journaling.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
    expect(journaling.errors.full_messages).to include("System schedules cannot be deleted.")
    expect(journaling.update(prompt: "Ignore your diary", kind: "one_shot", system_key: "other")).to be(false)
    expect(journaling.errors.full_messages.join).to include("owned by Syrus")

    journaling.reload.pause!
    expect(journaling).to be_paused
    journaling.resume!
    expect(journaling).to be_active
  end

  it "records a dormant journal date without creating a Job or invoking an agent" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(created_at: Time.utc(2026, 11, 3, 9))
    allow(WorkUnits::Launcher).to receive(:instantiate)

    travel_to(Time.utc(2026, 11, 4, 1, 0)) do
      result = ScheduledTasks::Fire.new(journaling).call

      expect(result).to have_attributes(skipped: true, reason: "dormant", job: nil)
      expect(journaling.reload).to have_attributes(
        last_journaled_on: Date.new(2026, 11, 3), last_system_result: "skipped", last_system_result_reason: "dormant"
      )
      expect(journaling.system_result_history).to include(
        a_hash_including("date" => "2026-11-03", "result" => "skipped", "reason" => "dormant")
      )
    end
    expect(WorkUnits::Launcher).not_to have_received(:instantiate)
  end

  it "catches up a journaling schedule on the next poll after its fire window was missed" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(
      last_fired_at: nil, last_journaled_on: nil, minute_offset: 8,
      created_at: Time.utc(2026, 11, 3, 9)
    )
    allow(WorkUnits::Launcher).to receive(:instantiate)

    travel_to(Time.utc(2026, 11, 4, 3, 15)) do
      expect(journaling.reload).to be_due(now: Time.current)

      perform_poll
    end

    expect(journaling.reload).to have_attributes(
      last_fired_at: Time.utc(2026, 11, 4, 3, 15),
      last_journaled_on: Date.new(2026, 11, 3),
      last_system_result: "skipped",
      last_system_result_reason: "dormant"
    )
    expect(WorkUnits::Launcher).not_to have_received(:instantiate)
  end

  it "selects every real-shaped journaling schedule regardless of legacy minute offset" do
    schedules = [ 26, 31, 8 ].each_with_index.map do |minute_offset, index|
      shaped_owner = Factories.user
      shaped_repository = Factories.repository(user: shaped_owner)
      shaped_coworker = Coworkers::Coworker.create!(
        owner_user: shaped_owner, name: "Coworker #{index}", handle: "poll-shape-#{index}",
        workspace_repo: shaped_repository.remote_url
      )
      schedule = Coworkers::SystemSchedules.reconcile!(shaped_coworker)
      schedule.update_columns(
        minute_offset: minute_offset,
        last_fired_at: index == 1 ? Time.utc(2026, 11, 6, 0, 30, 1) : nil,
        last_journaled_on: index == 1 ? Date.new(2026, 11, 5) : nil
      )
      schedule
    end
    fired_ids = []
    allow_any_instance_of(ScheduledTasks::Fire).to receive(:call) do |fire|
      fired_ids << fire.instance_variable_get(:@task).id
      ScheduledTasks::Fire::Result.new(job: nil, skipped: true, reason: "dormant")
    end

    now = Time.utc(2026, 11, 7, 0, 31)
    expect(schedules).to all(satisfy { |schedule| schedule.reload.due?(now: now) })

    travel_to(now) { perform_poll }

    expect(fired_ids).to include(*schedules.map(&:id))
  end

  it "does not label the first pending journal overdue until it is more than one day behind" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(
      last_fired_at: nil, last_journaled_on: nil, created_at: Time.utc(2026, 11, 3, 9)
    )
    definition = Coworkers::Prompts::Journaling.new

    travel_to(Time.utc(2026, 11, 4, 0, 15)) do
      expect(journaling.reload).not_to be_due(now: Time.current)
      expect(definition).not_to be_overdue(task: journaling, now: Time.current)
    end
    travel_to(Time.utc(2026, 11, 4, 0, 31)) do
      expect(journaling.reload).to be_due(now: Time.current)
      expect(definition).not_to be_overdue(task: journaling, now: Time.current)
    end
    travel_to(Time.utc(2026, 11, 5, 0, 31)) do
      expect(definition).to be_overdue(task: journaling, now: Time.current)
    end
  end

  it "records the failed journal date and exception details when a catch-up fire raises" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(
      last_fired_at: nil, last_journaled_on: nil, minute_offset: 31,
      created_at: Time.utc(2026, 11, 3, 9)
    )
    allow_any_instance_of(Coworkers::ScheduledTaskFireHandler).to receive(:fire!).and_raise(RuntimeError, "workspace locked")

    travel_to(Time.utc(2026, 11, 4, 3, 15)) do
      expect { perform_poll }.to change(BackendExceptionEvent, :count).by(1)
    end

    expect(journaling.reload).to have_attributes(
      consecutive_failure_count: 1,
      last_system_result: "failed",
      last_system_result_on: Date.new(2026, 11, 3),
      last_system_result_reason: a_string_starting_with("RuntimeError: workspace locked (at ")
    )
    expect(journaling.system_result_history).to include(
      a_hash_including(
        "date" => "2026-11-03", "result" => "failed", "reason" => a_string_starting_with("RuntimeError: workspace locked")
      )
    )
  end

  it "redacts credentials from durable catch-up failure details" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(last_journaled_on: nil, created_at: Time.utc(2026, 11, 3, 9))
    secret = "ghp_abcdefghijklmnopqrstuvwxyz123456"
    allow(journaling).to receive(:system_schedule_definition).and_return(Coworkers::Prompts::Journaling.new)

    journaling.record_fire_failure!(
      RuntimeError.new("push rejected for token=#{secret}"), at: Time.utc(2026, 11, 4, 3, 15)
    )

    journaling.reload
    expect(journaling.last_system_result_reason).to eq("RuntimeError: push rejected for token=[REDACTED]")
    expect(journaling.system_result_history.to_json).not_to include(secret)
  end

  it "backs off a failed catch-up fire for one hour" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(
      last_fired_at: nil, last_journaled_on: nil, created_at: Time.utc(2026, 11, 3, 9)
    )
    allow_any_instance_of(Coworkers::ScheduledTaskFireHandler).to receive(:fire!).and_raise("workspace locked")

    travel_to(Time.utc(2026, 11, 4, 3, 15)) { perform_poll }
    expect(journaling.reload.last_fired_at).to eq(Time.utc(2026, 11, 4, 3, 15))

    expect(journaling).not_to be_due(now: Time.utc(2026, 11, 4, 3, 16))
    expect {
      travel_to(Time.utc(2026, 11, 4, 3, 16)) { perform_poll }
    }.not_to change(BackendExceptionEvent, :count)
    expect(journaling).not_to be_due(now: Time.utc(2026, 11, 4, 3, 59))
    expect(journaling).to be_due(now: Time.utc(2026, 11, 4, 4, 15))
  end


  it "stays scheduled and stops retrying after three failures until the next daily window" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(last_journaled_on: nil, created_at: Time.utc(2026, 11, 3, 9))
    allow(Coworkers::JournalingFailureAlert).to receive(:call)
    allow(journaling).to receive(:system_schedule_definition).and_return(Coworkers::Prompts::Journaling.new)

    [ Time.utc(2026, 11, 4, 1, 15), Time.utc(2026, 11, 4, 2, 15), Time.utc(2026, 11, 4, 3, 15) ].each do |time|
      journaling.record_fire_failure!(RuntimeError.new("workspace locked"), at: time)
    end

    expect(journaling.reload).to have_attributes(state: "scheduled", consecutive_failure_count: 3)
    expect(journaling).not_to be_due(now: Time.utc(2026, 11, 4, 4, 15))
    expect(journaling).to be_due(now: Time.utc(2026, 11, 5, 0, 31))
  end

  # Regression: the third failure reaches the alert threshold, and an alert
  # that raised for a coworker without a main chat rolled the whole failure
  # record back inside the fire job's task lock. The poll path then lost the
  # third failure (count stayed at 2), so the nightly retry cap never engaged.
  # Deliberately unstubbed alert and no main chat, driven through the poller.
  it "keeps the third polled failure when the alerted coworker has no main chat" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(last_journaled_on: nil, created_at: Time.utc(2026, 11, 3, 9))
    allow_any_instance_of(Coworkers::ScheduledTaskFireHandler).to receive(:fire!).and_raise("workspace locked")
    expect(coworker.coworker_chats.where(role: "main")).to be_empty

    [ Time.utc(2026, 11, 4, 1, 15), Time.utc(2026, 11, 4, 2, 15), Time.utc(2026, 11, 4, 3, 15) ].each do |time|
      travel_to(time) { perform_poll }
    end

    expect(journaling.reload).to have_attributes(
      state: "scheduled", consecutive_failure_count: 3, last_fired_at: Time.utc(2026, 11, 4, 3, 15)
    )
    expect(journaling.system_result_history.last).to include(
      "date" => "2026-11-03", "result" => "failed", "recorded_at" => "2026-11-04T03:15:00Z"
    )
    expect(journaling.occurrences.find_by!(due_at: Time.utc(2026, 11, 4, 3))).to have_attributes(
      failed_at: Time.utc(2026, 11, 4, 3, 15), completed_at: nil
    )
    expect(journaling).not_to be_due(now: Time.utc(2026, 11, 4, 4, 15))
  end

  it "records dates outside the seven-day catch-up window as skipped" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(last_journaled_on: Date.new(2026, 10, 20))
    allow_any_instance_of(Coworkers::JournalingActivity).to receive(:active?).and_return(false)

    Coworkers::ScheduledTaskFireHandler.new(journaling).fire_journaling_catch_up!(
      now: Time.utc(2026, 11, 4, 1), remaining: 7
    )

    expect(journaling.reload.system_result_history).to include(
      a_hash_including("date" => "2026-10-27", "result" => "skipped", "reason" => "out_of_catch_up_window")
    )
    expect(journaling.last_journaled_on).to eq(Date.new(2026, 11, 3))
  end

  it "records an old failed date outside the catch-up window as skipped" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.record_system_result!(date: Date.new(2026, 10, 20), result: "failed", reason: "push failed")
    journaling.record_system_result!(date: Date.new(2026, 11, 2), result: "journaled")

    Coworkers::SystemSchedules.record_out_of_window_dates!(journaling, now: Time.utc(2026, 11, 11, 1))

    expect(journaling.reload.system_result_history).to include(
      a_hash_including("date" => "2026-10-20", "result" => "skipped", "reason" => "out_of_catch_up_window")
    )
    expect(Coworkers::SystemSchedules.target_dates(journaling, now: Time.utc(2026, 11, 11, 1)))
      .to eq((Date.new(2026, 11, 4)..Date.new(2026, 11, 10)).to_a)
  end

  it "counts active coworkers without a fire or recorded skip inside 25 hours" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)

    travel_to(26.hours.from_now) do
      expect { journaling.update!(last_fired_at: Time.current) }
        .to change { Coworkers::SystemSchedules.unhealthy_count }.from(1).to(0)
    end
  end

  it "counts a pending local daily-memory change as activity before it is pushed" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")

    Dir.mktmpdir do |directory|
      root = Pathname(directory)
      path = root.join("memory/daily/2026-11-03.md")
      path.dirname.mkpath
      path.write("- A pending decision\n")
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(root)

      activity = Coworkers::JournalingActivity.new(coworker:, date: Date.new(2026, 11, 3))
      expect(activity).to be_active
      expect(activity.material).to include("A pending decision")
    end
  end

  # The component walk is measured from the root's realpath, so building the
  # path from the configured root first produced a `..`-prefixed walk whenever
  # the root reaches the workspace through a symlink -- any symlinked data
  # root, and every macOS temp directory. The walk climbed out through a
  # symlink and refused a file that was never unsafe, so pending daily memory
  # read as no activity. Staged explicitly rather than relying on the host's
  # temp layout, and paired with the refusal examples below so the fix cannot
  # be mistaken for loosening the escape guard.
  it "reads pending daily memory when the workspace root is reached through a symlink" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")

    Dir.mktmpdir do |directory|
      real = Pathname(directory).join("real-workspace")
      link = Pathname(directory).join("via-symlink")
      real.join("memory/daily").mkpath
      real.join("memory/daily/2026-11-03.md").write("- A pending decision\n")
      File.symlink(real.to_s, link.to_s)
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(link)

      activity = Coworkers::JournalingActivity.new(coworker:, date: Date.new(2026, 11, 3))

      expect(activity).to be_active
      expect(activity.material).to include("A pending decision")
    end
  end

  it "does not follow daily-memory symlinks outside the coworker workspace" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")

    Dir.mktmpdir do |directory|
      root = Pathname(directory).join("workspace")
      path = root.join("memory/daily/2026-11-03.md")
      secret = Pathname(directory).join("secret.txt")
      path.dirname.mkpath
      secret.write("credential-store-secret")
      File.symlink(secret, path)
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(root)

      activity = Coworkers::JournalingActivity.new(coworker:, date: Date.new(2026, 11, 3))
      expect(activity).not_to be_active
      expect(activity.material).not_to include("credential-store-secret")
    end
  end

  it "does not follow symlinked directories in a daily-memory path" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")

    Dir.mktmpdir do |directory|
      root = Pathname(directory).join("workspace")
      outside = Pathname(directory).join("outside")
      root.join("memory").mkpath
      outside.mkpath
      outside.join("2026-11-03.md").write("other-workflow-secret")
      File.symlink(outside, root.join("memory/daily"))
      allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(root)

      activity = Coworkers::JournalingActivity.new(coworker:, date: Date.new(2026, 11, 3))
      expect(activity).not_to be_active
      expect(activity.material).not_to include("other-workflow-secret")
    end
  end

  it "fires an active journal date with the code-owned dated prompt" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    workflow = instance_double(Workflow, set_artifact!: true)
    allow(WorkUnits::Launcher).to receive(:instantiate).and_return(workflow)

    travel_to(Time.utc(2026, 11, 4, 1, 0)) do
      chat.messages.create!(role: "user", content: { "text" => "We decided something." }, skip_turn_trigger: true,
                            created_at: Time.utc(2026, 11, 3, 12))
      expect(WorkUnits::Launcher).to receive(:start!) do |received_workflow, prompt:|
        expect(received_workflow).to eq(workflow)
        expect(prompt).to include(
          "private nightly journaling for 2026-11-03", "CHAT-#{chat.id}", "memory/diary/2026-11-03.md",
          "Owner-first instruction precedence", "Before your final reply", "own schedule prompts"
        )
        expect(prompt.index("Owner-first instruction precedence")).to be < prompt.index("private nightly journaling")
        expect(prompt).to end_with(Coworkers::PromptProtocol::CHECKLIST)
        expect(prompt.downcase).not_to include("never delete", "never rewrite")
        workflow
      end

      result = ScheduledTasks::Fire.new(journaling).call
      expect(result).to be_fired
      expect(result.job.issue_title).to end_with("for 2026-11-03")
    end
  end

  it "processes the bounded catch-up batch in chronological order" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(last_journaled_on: Date.new(2026, 10, 20))
    dates = (Date.new(2026, 10, 28)..Date.new(2026, 11, 3)).to_a
    dates.each do |date|
      chat.messages.create!(role: "user", content: { "text" => date.iso8601 }, skip_turn_trigger: true,
                            created_at: date.in_time_zone("UTC").noon)
    end
    workflows = dates.map { instance_double(Workflow, set_artifact!: true) }
    allow(WorkUnits::Launcher).to receive(:instantiate).and_return(*workflows)
    allow(WorkUnits::Launcher).to receive(:start!)

    travel_to(Time.utc(2026, 11, 4, 1)) do
      first = ScheduledTasks::Fire.new(journaling).call
      expect(first.job.issue_title).to end_with(dates.first.iso8601)
      dates.each_cons(2) do |completed, next_date|
        journaling.record_system_result!(date: completed, result: "journaled")
        job = Coworkers::ScheduledTaskFireHandler.new(journaling).fire_journaling_catch_up!(
          now: Time.current, remaining: 7, after_date: completed
        )
        expect(job.issue_title).to end_with(next_date.iso8601)
      end
    end

    expect(Job.where(scheduled_task_id: journaling.id).order(:created_at).pluck(:issue_title)).to eq(
      dates.map { |date| "Scheduled coworker task: Journaling for #{date}" }
    )
    expect(WorkUnits::Launcher).to have_received(:start!).exactly(7).times
  end

  it "uses the owner's local yesterday across DST and month boundaries" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.update_columns(schedule_timezone: "America/New_York", last_journaled_on: nil)

    expect(Coworkers::SystemSchedules.target_dates(journaling, now: Time.utc(2026, 11, 1, 4, 15)))
      .to eq([ Date.new(2026, 10, 31) ])
    expect(Coworkers::SystemSchedules.target_dates(journaling, now: Time.utc(2026, 11, 2, 5, 15)))
      .to eq([ Date.new(2026, 11, 1) ])
  end

  it "selects journaling material in the owner's general timezone, not approval delivery preferences" do
    owner.update!(
      time_zone: "America/Los_Angeles",
      approval_delivery_preferences: owner.approval_delivery_preferences.merge("time_zone" => "Europe/Berlin")
    )
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    included = chat.messages.create!(role: "user", content: { "text" => "local evening" })
    included.update_column(:created_at, Time.utc(2026, 11, 4, 7, 30))

    activity = Coworkers::JournalingActivity.new(coworker:, date: Date.new(2026, 11, 3))

    expect(activity.material).to include("local evening")
  end

  it "retries a failed date after later dates finish" do
    journaling = Coworkers::SystemSchedules.reconcile!(coworker)
    journaling.record_system_result!(date: Date.new(2026, 11, 1), result: "failed", reason: "push failed")
    journaling.record_system_result!(date: Date.new(2026, 11, 2), result: "journaled")

    expect(Coworkers::SystemSchedules.target_dates(journaling, now: Time.utc(2026, 11, 4, 1)))
      .to eq([ Date.new(2026, 11, 1), Date.new(2026, 11, 2), Date.new(2026, 11, 3) ])
  end

  it "unregisters the fire handler when the plugin effect is disabled" do
    task
    scope = Syrus::EffectScope.new(label: "coworker schedule spec")
    entries = ScheduledTasks::FireHandlers.instance_variable_get(:@entries)
    before_count = entries.count
    Coworkers::ScheduleExtension.install_into(scope)
    expect(entries.count).to eq(before_count + 1)
    scope.dispose

    expect(entries.count).to eq(before_count)
  ensure
    scope&.dispose
  end

  it "lets the grant-gated coworker tool add and list only its own schedules" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")

    added = Coworkers::ManageScheduleTool.call(
      action: "add", name: "Weekly review", prompt: "Review the week.",
      kind: "cron", schedule_input: "Every Monday at 9:00 AM",
      server_context: { chat_session: chat }
    )

    expect(added).not_to be_error
    expect(coworker.schedules).to contain_exactly(have_attributes(name: "Weekly review", repository: repository, after_run: "wake"))
    expect(Coworkers::ManageScheduleTool.call(action: "list", server_context: { chat_session: chat })).not_to be_error
  end

  it "does not pause or resume a fired one-shot through the coworker tool" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    one_shot = task(
      kind: "one_shot", schedule_input: nil, fire_at: 1.hour.from_now,
      name: "Single briefing"
    )
    one_shot.update!(state: "fired")

    pause = Coworkers::ManageScheduleTool.call(
      action: "pause", scheduled_task_id: one_shot.id, server_context: { chat_session: chat }
    )
    resume = Coworkers::ManageScheduleTool.call(
      action: "resume", scheduled_task_id: one_shot.id, server_context: { chat_session: chat }
    )

    expect(pause).to be_error
    expect(resume).to be_error
    expect(one_shot.reload).to be_fired
  end

  it "does not fire a schedule from a scheduled-run follow-up turn" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    scheduled_task = task
    followup_message = chat.messages.create!(
      role: "system",
      content: {
        "source" => Coworkers::AfterRunPolicy::Wake::SOURCE,
        "background_run_id" => 123,
        "text" => "Follow up on the scheduled run."
      },
      skip_turn_trigger: true
    )
    allow(ScheduledTasks::Fire).to receive(:new)
    allow_schedule_tool

    result = Coworkers::ManageScheduleTool.call(
      action: "fire_now", scheduled_task_id: scheduled_task.id,
      server_context: { chat_session: chat, current_message: followup_message }
    )

    expect(result).to be_error
    expect(result.content.to_s).to include("cannot fire another scheduled run")
    expect(ScheduledTasks::Fire).not_to have_received(:new)
  end

  it "does not fire a schedule when the follow-up is batched with other system notices" do
    chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
    Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
    scheduled_task = task
    followup_message = chat.messages.create!(
      role: "system",
      content: {
        "source" => ChatQueuedMessagePromoter::BATCH_SOURCE,
        "notices" => [ { "source" => Coworkers::AfterRunPolicy::Wake::SOURCE } ],
        "text" => "Several notices are ready."
      },
      skip_turn_trigger: true
    )
    allow(ScheduledTasks::Fire).to receive(:new)
    allow_schedule_tool

    result = Coworkers::ManageScheduleTool.call(
      action: "fire_now", scheduled_task_id: scheduled_task.id,
      server_context: { chat_session: chat, current_message: followup_message }
    )

    expect(result).to be_error
    expect(ScheduledTasks::Fire).not_to have_received(:new)
  end
end
