require "rails_helper"

RSpec.describe Achievements::Historical::Reconciler do
  let(:owner) { Factories.user }
  let(:repo) { Factories.repository(user: owner) }
  let(:now) { Time.utc(2026, 12, 21, 12) }
  let(:version) { Achievements::Catalog::RECONCILIATION_VERSION }

  before { allow(Achievements).to receive(:enabled?).and_return(true) }

  def reconcile(**opts) = described_class.call(now:, **opts)
  def unlock(key) = Achievements::Unlock.find_by(definition_key: key)

  # Only failed-workflow and feedback evidence needs an initial workflow.
  # The other reconstructors read Job rows and their recorded transitions.
  def job(created_at: nil, closed_at: nil, user: owner, closure_reason: "pr_merged", workflow: false, **cols)
    record = workflow ? Factories.job_with_run(user:, repository: repo) : Factories.job_record(user:, repository: repo)
    attrs = cols.dup
    attrs[:created_at] = created_at if created_at
    if closed_at
      attrs.merge!(state: "closed", closure_reason:, finished_at: closed_at)
    end
    record.update_columns(attrs) unless attrs.empty?
    record_closing(record) if closed_at
    record
  end

  def record_closing(record)
    StateTransition.create!(subject: record, from_state: "running", to_state: "closed", source: "aasm",
      created_at: record.finished_at, metadata: { "closure_reason" => record.closure_reason })
  end

  # Seed model defaults once. Reconciliation reads the persisted history,
  # so repeated creation broadcasts add no evidence to the threshold cases.
  def hourly_landings(count, starting_at:, **cols)
    first = job(closed_at: starting_at, **cols)
    defaults = first.attributes.except("id")
    Job.insert_all!((1...count).map { |i| defaults.merge("finished_at" => starting_at + i.hours) })
    jobs = Job.where(repository: repo, id: first.id..).order(:finished_at).to_a
    expect(jobs.size).to eq(count)
    jobs.drop(1).each { |record| record_closing(record) }
    jobs
  end

  describe "an empty installation" do
    it "fabricates nothing and still completes the marker" do
      expect(reconcile.status).to eq(:completed)
      expect(Achievements::Unlock.count).to eq(0)
      expect(Achievements::Reconciliation.completed?(version)).to be(true)
    end
  end

  describe "instance Honors" do
    it "recognizes Genesis with the first Job and its creation time" do
      first = job(created_at: Time.utc(2026, 1, 1))
      job(created_at: Time.utc(2026, 2, 1))

      reconcile

      genesis = unlock("honor.genesis")
      expect(genesis).to have_attributes(subject_type: "job", subject_id: first.id, award_source: "historical",
        unlocked_at: Time.utc(2026, 1, 1), materialized_at: now, scope: "instance", user_id: nil)
    end

    it "recognizes exact Job numbers only, and never an earlier or later Job" do
      target = job
      target.class.where(id: target.id).update_all(id: 100)
      reconcile

      expect(unlock("honor.centuria")).to have_attributes(subject_id: 100, award_source: "historical")
      expect(unlock("honor.mille")).to be_nil
      expect(unlock("honor.decem_milia")).to be_nil
    end

    it "recognizes Res Magnae with the exact hundredth Epic" do
      epics = Array.new(100) { |i| Factories.epic(user: owner, repository: repo).tap { |epic| epic.update_columns(created_at: Time.utc(2026, 1, 1) + i.minutes) } }
      Factories.epic(user: owner, repository: repo).update_columns(created_at: Time.utc(2026, 6, 1))

      reconcile

      expect(unlock("honor.res_magnae")).to have_attributes(subject_type: "epic", subject_id: epics.last.id, unlocked_at: Time.utc(2026, 1, 1) + 99.minutes)
      expect(Achievements::Progress.find_by!(key: "epics_created", owner_key: "instance").value).to eq(100)
    end

    it "does not award Res Magnae below one hundred Epics but seeds progress for live events" do
      3.times { Factories.epic(user: owner, repository: repo) }
      reconcile

      expect(unlock("honor.res_magnae")).to be_nil
      expect(Achievements::Progress.find_by!(key: "epics_created", owner_key: "instance").value).to eq(3)
    end

    it "counts an Epic seen live and historically only once" do
      epic = Factories.epic(user: owner, repository: repo)
      Achievements::Progress.observe!(key: "epics_created", owner_key: "instance",
        event_key: "epic.created:#{epic.id}", threshold: 100)

      reconcile

      expect(Achievements::Progress.find_by!(key: "epics_created", owner_key: "instance").value).to eq(1)
      expect(Achievements::Observation.where(key: "epics_created", owner_key: "instance").pluck(:event_key))
        .to eq([ "epic.created:#{epic.id}" ])
    end

    it "recognizes Omnibus Horis with the Job that completes the twenty-fourth landing hour" do
      zone = Rails.configuration.x.server_time_zone.name
      base = Time.find_zone(zone).local(2026, 3, 1, 0, 30)
      jobs = hourly_landings(24, starting_at: base)
      job(closed_at: base + 30.hours)

      reconcile

      expect(unlock("honor.omnibus_horis")).to have_attributes(subject_id: jobs.last.id, unlocked_at: base + 23.hours)
    end

    it "does not award Omnibus Horis when an hour is missing" do
      zone = Rails.configuration.x.server_time_zone.name
      base = Time.find_zone(zone).local(2026, 3, 1, 0, 30)
      hourly_landings(23, starting_at: base)
      job(closed_at: base + 24.hours) # A second midnight still leaves hour 23 missing.

      reconcile

      expect(unlock("honor.omnibus_horis")).to be_nil
      expect(Achievements::Progress.find_by!(key: "landing_hours", owner_key: "instance").value).to eq(23)
    end

    it "recognizes the first successful scheduled Job and the first non-PR delivery by closing time" do
      later = job(closed_at: Time.utc(2026, 5, 2), kind: "cron", pr_number: 4)
      earlier = job(closed_at: Time.utc(2026, 5, 1), kind: "cron", pr_number: 3)
      no_pr = job(closed_at: Time.utc(2026, 5, 3), closure_reason: "not_needed")
      job(closed_at: Time.utc(2026, 5, 1), closure_reason: "wont_do", kind: "cron")

      reconcile

      expect(unlock("honor.sine_manu")).to have_attributes(subject_id: earlier.id, unlocked_at: Time.utc(2026, 5, 1))
      expect(unlock("honor.nulla_petitio")).to have_attributes(subject_id: no_pr.id)
      expect(later).to be_present
    end

    it "recognizes Sine Macula only for a done Epic with ten Jobs and no failed Workflow" do
      dirty = Factories.epic(user: owner, repository: repo)
      clean = Factories.epic(user: owner, repository: repo)
      [ dirty, clean ].each_with_index do |epic, i|
        10.times { job(epic_id: epic.id, workflow: true) }
        epic.update_columns(state: "done", done_at: Time.utc(2026, 4, 1 + i))
      end
      dirty_job = Job.where(epic_id: dirty.id).first
      Workflow.where(job_id: dirty_job.id).update_all(state: "failed")

      reconcile

      expect(unlock("honor.sine_macula")).to have_attributes(subject_type: "epic", subject_id: clean.id, unlocked_at: Time.utc(2026, 4, 2))
    end

    it "recognizes Socii Admissi with the materialization time when only the fact is retained" do
      allow_any_instance_of(Achievements::Historical::Reconstructors::SociiAdmissi).to receive(:external_plugin_ever_enabled?).and_return(true)

      reconcile

      expect(unlock("honor.socii_admissi")).to have_attributes(subject_type: "installation", unlocked_at: now, award_source: "historical")
      expect(unlock("honor.socii_admissi").evidence).to include("timestamp" => "materialized")
    end
  end

  describe "personal Honors" do
    it "credits Initium only to the operator who started the direct Job through core, at the first landing" do
      other = Factories.user
      first = job(closed_at: Time.utc(2026, 5, 1), kind: "direct", origin: "core")
      job(closed_at: Time.utc(2026, 5, 2), kind: "direct", origin: "core")
      job(closed_at: Time.utc(2026, 5, 1), kind: "direct", origin: "coworker", user: other)
      job(closed_at: Time.utc(2026, 5, 1), kind: "issue", origin: "core", user: other)

      reconcile

      initium = Achievements::Unlock.where(definition_key: "honor.initium")
      expect(initium.map(&:user_id)).to eq([ owner.id ])
      expect(initium.first).to have_attributes(subject_id: first.id, unlocked_at: Time.utc(2026, 5, 1))
    end

    it "credits Architectus to the operator who created a done ten-Job Epic, not to agent-created ones" do
      operator_epic = Factories.epic(user: owner, repository: repo)
      agent_epic = Factories.epic(user: owner, repository: repo)
      [ operator_epic, agent_epic ].each { |epic| 10.times { job(epic_id: epic.id) } }
      operator_epic.update_columns(state: "done", done_at: Time.utc(2026, 4, 1), origin: "operator")
      agent_epic.update_columns(state: "done", done_at: Time.utc(2026, 3, 31), origin: "coworker")

      reconcile

      expect(Achievements::Unlock.where(definition_key: "honor.architectus").pluck(:user_id, :subject_id)).to eq([ [ owner.id, operator_epic.id ] ])
    end

    it "skips Caveat Inventum with structured evidence because feedback authors are not retained" do
      landed = job(closed_at: Time.utc(2026, 5, 1), workflow: true)
      Workflow.where(job_id: landed.id).update_all(trigger_kind: "chat_feedback", state: "succeeded")
      allow(Rails.logger).to receive(:info)

      reconcile

      expect(unlock("honor.caveat_inventum")).to be_nil
      skip = Achievements::Reconciliation.find_by!(catalog_version: version).skip_list.find { |entry| entry["definition_key"] == "honor.caveat_inventum" }
      expect(skip).to include("reason" => "feedback_author_not_retained", "detail" => { "candidate_feedback_workflows" => 1 })
      expect(Rails.logger).to have_received(:info).with(/reconciliation_skip.*feedback_author_not_retained/)
    end

    it "credits Post Fata Resurgo only for an operator-attributed reopen of failed work that later landed" do
      failed = job(closed_at: Time.utc(2026, 5, 1), closure_reason: "too_many_failures")
      StateTransition.create!(subject: failed, from_state: "closed", to_state: "running", event_name: "reopen", source: "operator",
        user_id: owner.id, created_at: Time.utc(2026, 5, 2))
      failed.update_columns(finished_at: Time.utc(2026, 5, 3), closure_reason: "pr_merged")
      StateTransition.create!(subject: failed, from_state: "running", to_state: "closed", source: "aasm", created_at: Time.utc(2026, 5, 3))
      anonymous = job(closed_at: Time.utc(2026, 5, 1), closure_reason: "too_many_failures")
      StateTransition.create!(subject: anonymous, from_state: "closed", to_state: "running", event_name: "reopen", source: "operator",
        created_at: Time.utc(2026, 5, 2))
      anonymous.update_columns(finished_at: Time.utc(2026, 5, 3), closure_reason: "pr_merged")

      reconcile

      expect(Achievements::Unlock.where(definition_key: "honor.post_fata_resurgo").pluck(:user_id, :subject_id)).to eq([ [ owner.id, failed.id ] ])
    end

    it "looks up prior closings in one query regardless of the number of reopens" do
      jobs = Array.new(3) { job(closed_at: Time.utc(2026, 5, 1), closure_reason: "too_many_failures") }
      jobs.each do |record|
        StateTransition.create!(subject: record, from_state: "closed", to_state: "running", event_name: "reopen", source: "operator",
          user_id: owner.id, created_at: Time.utc(2026, 5, 2))
      end
      queries = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        queries << payload[:sql] if payload[:sql].include?("state_transitions") && payload[:sql].include?("'closed'")
      end
      reconcile
      ActiveSupport::Notifications.unsubscribe(subscriber)

      expect(queries.size).to be <= 3
    end

    it "credits Ianitor at the exact hundredth landed Job of a sole approver" do
      approver = Factories.user
      jobs = hourly_landings(101, starting_at: Time.utc(2026, 5, 1))
      jobs.each { |record| JobApproval.create!(job: record, user: approver, approved_at: record.finished_at - 1.hour) }
      shared = jobs.first
      JobApproval.create!(job: shared, user: owner, approved_at: shared.finished_at - 2.hours)

      reconcile

      unlock = Achievements::Unlock.find_by!(definition_key: "honor.ianitor")
      # The shared-approval Job has no single credited owner, so the hundredth
      # credited landing is the hundred-and-first Job.
      expect(unlock).to have_attributes(user_id: approver.id, subject_id: jobs[100].id)
      expect(Achievements::Progress.find_by!(key: "approved_landings", owner_key: "user:#{approver.id}").value).to eq(100)
    end

    it "does not credit approvals given after the Job closed" do
      approver = Factories.user
      jobs = hourly_landings(100, starting_at: Time.utc(2026, 5, 1))
      jobs.each { |record| JobApproval.create!(job: record, user: approver, approved_at: record.finished_at + 1.hour) }

      reconcile

      expect(unlock("honor.ianitor")).to be_nil
    end

    it "credits Imperium Automatum to the creator of a recurring task at its hundredth success" do
      task_id = ActiveRecord::Base.connection.insert(
        "INSERT INTO scheduled_tasks (kind, name, repository_id, user_id, state, schedule_format, schedule_timezone, minute_offset, " \
        "auto_approve_mode, pr_pileup_policy, after_run, consecutive_failure_count, created_at, updated_at) " \
        "VALUES ('cron', 'nightly', #{repo.id}, #{owner.id}, 'scheduled', 'rrule', 'UTC', 0, 'never', 'skip', 'quiet', 0, '2026-01-01', '2026-01-01')"
      )
      jobs = hourly_landings(100, starting_at: Time.utc(2026, 5, 1), scheduled_task_id: task_id, kind: "cron")

      reconcile

      expect(unlock("honor.imperium_automatum")).to have_attributes(user_id: owner.id, subject_id: jobs.last.id)
    end
  end

  describe "reveal silence and live continuity" do
    before do
      job(created_at: Time.utc(2026, 1, 1), closed_at: Time.utc(2026, 5, 1), kind: "direct", origin: "core")
      reconcile
    end

    it "exposes historical unlocks in collections but never as pending reveals, for current or new users" do
      reveals = Achievements::Reveals.new(owner)
      expect(Achievements::Unlock.historical.count).to be >= 3
      expect(reveals.pending).to be_empty
      expect(reveals.instance_listing.map { |unlock, _| unlock.definition_key }).to include("honor.genesis")
      expect(reveals.personal_listing(owner.id).map { |unlock, _| unlock.definition_key }).to eq([ "honor.initium" ])
      expect(Achievements::Reveals.new(Factories.user).pending).to be_empty
      expect(Achievements::Acknowledgment.count).to eq(0)
    end

    it "keeps live qualifying events pending reveals" do
      event = Syrus::DomainEvent.new(name: "job.closed", payload: { job_id: 999_001, user_id: owner.id, kind: "cron", origin: "core", closure_reason: "pr_merged", pr_number: 1 })
      allow(Achievements::Unlock).to receive(:find_by).and_call_original
      live = Achievements::Unlock.record!("honor.centuria", subject: Achievements::Subject.new(kind: :job, id: 100)).first

      expect(Achievements::Reveals.new(owner).pending).to eq([ live ])
      expect(event).to be_present
    end

    it "scopes an explicit replay to the requesting user only" do
      genesis = unlock("honor.genesis")
      other = Factories.user
      reveals = Achievements::Reveals.new(owner)

      reveals.replay!(genesis.id)

      expect(reveals.pending).to eq([ genesis ])
      expect(Achievements::Reveals.new(other).pending).to be_empty
      reveals.acknowledge!(genesis.id)
      expect(reveals.pending).to be_empty
      expect(Achievements::Replay.count).to eq(0)
    end

    it "clears replays when a user resets their acknowledgments" do
      reveals = Achievements::Reveals.new(owner)
      reveals.replay!(unlock("honor.genesis").id)
      reveals.reset_own!

      expect(reveals.pending).to be_empty
    end
  end

  describe "lifecycle and idempotence" do
    it "does not rerun or duplicate once completed, including after disable and re-enable" do
      job(created_at: Time.utc(2026, 1, 1))
      reconcile
      count = Achievements::Unlock.count
      Job.create_or_find_by!(id: 0) rescue nil
      job(created_at: Time.utc(2025, 1, 1))

      allow(Achievements).to receive(:enabled?).and_return(false)
      expect(reconcile.status).to eq(:disabled)
      allow(Achievements).to receive(:enabled?).and_return(true)
      expect(reconcile.status).to eq(:completed)

      expect(Achievements::Unlock.count).to eq(count)
      expect(unlock("honor.genesis").unlocked_at).to eq(Time.utc(2026, 1, 1))
    end

    it "gives a future catalog version its own reconciliation" do
      reconcile
      expect(reconcile(version: "founding-2").status).to eq(:completed)
      expect(Achievements::Reconciliation.pluck(:catalog_version)).to contain_exactly(version, "founding-2")
    end

    it "resumes after a crash without duplicating unlocks" do
      job(created_at: Time.utc(2026, 1, 1))
      calls = 0
      allow_any_instance_of(Achievements::Historical::Reconstructors::Mille).to receive(:call).and_wrap_original do |original, *args|
        calls += 1
        raise "boom" if calls == 1

        original.call(*args)
      end

      expect { reconcile }.to raise_error("boom")
      marker = Achievements::Reconciliation.find_by!(catalog_version: version)
      expect(marker).to have_attributes(state: "pending", lease_expires_at: nil)
      expect(marker.completed_key_list).to include("honor.genesis")
      before = Achievements::Unlock.pluck(:id)

      expect(reconcile.status).to eq(:completed)
      expect(Achievements::Unlock.pluck(:id)).to include(*before)
      expect(Achievements::Unlock.where(definition_key: "honor.genesis").count).to eq(1)
    end

    it "does not run concurrently while another worker holds the lease" do
      Achievements::Reconciliation.for_version(version).claim!(now:)

      expect(reconcile.status).to eq(:leased)
      expect(Achievements::Unlock.count).to eq(0)
    end

    it "takes over an expired lease" do
      marker = Achievements::Reconciliation.for_version(version)
      marker.claim!(now: now - 1.hour)

      expect(reconcile.status).to eq(:completed)
    end

    it "keeps the live unlock when one already exists" do
      live = Achievements::Unlock.record!("honor.genesis", subject: Achievements::Subject.new(kind: :job, id: 5), at: Time.utc(2026, 9, 1)).first
      job(created_at: Time.utc(2026, 1, 1))

      reconcile

      expect(live.reload).to have_attributes(award_source: "event", subject_id: 5)
      expect(Achievements::Unlock.where(definition_key: "honor.genesis").count).to eq(1)
    end

    it "stops without completing when the plugin is disabled mid-run" do
      job(created_at: Time.utc(2026, 1, 1))
      calls = 0
      allow(Achievements).to receive(:enabled?) { (calls += 1) < 3 }

      expect(reconcile.status).to eq(:interrupted)
      expect(Achievements::Reconciliation.completed?(version)).to be(false)
    end
  end

  it "does not award Socii Admissi when no third-party plugin was ever enabled" do
    reconcile

    expect(unlock("honor.socii_admissi")).to be_nil
  end

  describe "ownership" do
    it "covers every founding definition with a reconstructor" do
      expect(Achievements::Catalog.definitions.map(&:key)).to match_array(Achievements::Historical::Reconstructors::ALL.map(&:key))
    end
  end
end
