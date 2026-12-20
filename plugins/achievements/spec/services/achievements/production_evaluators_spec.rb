require "rails_helper"

RSpec.describe "production achievement evaluators" do
  let(:user) { Factories.user }

  def event(name, **payload)
    Syrus::DomainEvent.new(name:, payload: payload, occurred_at: payload.delete(:occurred_at))
  end

  it "registers the exact sixteen production honors alongside examples" do
    keys = Achievements::Catalog.production.map(&:key)
    expect(keys.size).to eq(16)
    expect(keys).to contain_exactly(
      "honor.genesis", "honor.centuria", "honor.mille", "honor.decem_milia", "honor.res_magnae",
      "honor.omnibus_horis", "honor.sine_manu", "honor.nulla_petitio", "honor.socii_admissi",
      "honor.sine_macula", "honor.initium", "honor.caveat_inventum", "honor.architectus",
      "honor.post_fata_resurgo", "honor.ianitor", "honor.imperium_automatum"
    )
    expect(Achievements::Catalog.examples).to all(satisfy { |definition| definition.key.start_with?("example.") })
  end

  it "honors exact Job-number boundaries without backfilling earlier numbers" do
    Achievements::Evaluation.call(event("job.created", job_id: 99, user_id: user.id, kind: "direct"))
    expect(Achievements::Unlock.where(definition_key: "honor.centuria")).to be_empty

    Achievements::Evaluation.call(event("job.created", job_id: 100, user_id: user.id, kind: "direct"))
    expect(Achievements::Unlock.find_by!(definition_key: "honor.centuria").subject_id).to eq(100)
  end

  it "awards Genesis to the first Job observed after activation, regardless of its number" do
    Achievements::Evaluation.call(event("job.created", job_id: 77, user_id: user.id, kind: "direct"))
    Achievements::Evaluation.call(event("job.created", job_id: 78, user_id: user.id, kind: "direct"))

    expect(Achievements::Unlock.find_by!(definition_key: "honor.genesis").subject_id).to eq(77)
  end

  it "credits feedback only to its author when the same Job later lands" do
    author = Factories.user
    job_id = 812
    Achievements::EventTracking.record(event("job.feedback_created", job_id:, workflow_id: 7, user_id: author.id))
    closed = event("job.closed", job_id:, user_id: user.id, kind: "issue", origin: "github_source",
      closure_reason: "pr_merged", pr_number: 4, workflow_id: 7)

    Achievements::Evaluation.call(closed)
    expect(Achievements::Unlock.find_by!(definition_key: "honor.caveat_inventum").user_id).to eq(author.id)
  end

  it "binds feedback credit to the exact follow-up Workflow when multiple users act on a Job" do
    first_author = Factories.user
    landing_author = Factories.user
    job_id = 818
    Achievements::EventTracking.record(event("job.feedback_created", job_id:, workflow_id: 71, user_id: first_author.id))
    Achievements::EventTracking.record(event("job.feedback_created", job_id:, workflow_id: 72, user_id: landing_author.id))

    Achievements::Evaluation.call(event("job.closed", job_id:, workflow_id: 72, user_id: nil, kind: "issue",
      origin: "github_source", closure_reason: "pr_merged", pr_number: 12))

    expect(Achievements::Unlock.find_by!(definition_key: "honor.caveat_inventum").user_id).to eq(landing_author.id)
  end

  it "does not credit an incidental Job creator for feedback or retry honors" do
    closed = event("job.closed", job_id: 813, user_id: user.id, kind: "direct", origin: "core",
      closure_reason: "pr_merged", pr_number: 4)
    Achievements::Evaluation.call(closed)

    expect(Achievements::Unlock.where(definition_key: %w[honor.caveat_inventum honor.post_fata_resurgo])).to be_empty
  end

  it "attributes approval progress to the approver, never the Job creator" do
    approver = Factories.user
    Achievements::EventTracking.record(event("job.approved", job_id: 44, user_id: user.id, approved_by_user_id: approver.id))

    expect(Achievements::Progress.owner_for(key: "approval", event_key: 44)).to eq("user:#{approver.id}")
    expect(Achievements::Progress.marked?(key: "approval", owner_key: "user:#{user.id}", event_key: 44)).to be(false)
  end

  it "exposes the approver as the actor of an approval event" do
    approver = Factories.user
    adapter = Achievements::EventAdapters.for(
      event("job.approved", job_id: 44, user_id: user.id, approved_by_user_id: approver.id)
    )

    expect(adapter).to be_completed
    expect(adapter.attributed_user_id).to eq(approver.id)
  end

  it "records retry provenance only when the explicit action revives failed work" do
    Achievements::EventTracking.record(event("job.retry_requested", job_id: 45, workflow_id: 145, user_id: user.id, failed: false))
    Achievements::EventTracking.record(event("job.retry_requested", job_id: 46, workflow_id: 146, user_id: user.id, failed: true))

    expect(Achievements::Progress.owner_for(key: "retry_workflow", event_key: 145)).to be_nil
    expect(Achievements::Progress.owner_for(key: "retry_workflow", event_key: 146)).to eq("user:#{user.id}")
  end

  it "awards a successful retried Job to the operator who explicitly retried it" do
    job_id = 47
    Achievements::EventTracking.record(event("job.retry_requested", job_id:, workflow_id: 147, user_id: user.id, failed: true))

    Achievements::Evaluation.call(event("job.closed", job_id:, workflow_id: 147, user_id: nil, kind: "issue", origin: "github_source",
      closure_reason: "pr_merged", pr_number: 9))

    expect(Achievements::Unlock.find_by!(definition_key: "honor.post_fata_resurgo").user_id).to eq(user.id)
  end

  it "does not fall back to a reopener when retry provenance for the landing Workflow is ambiguous" do
    reopener = Factories.user
    other_user = Factories.user
    job_id = 49
    workflow_id = 149
    Achievements::EventTracking.record(event("job.reopened", job_id:, user_id: reopener.id, failed: true))
    Achievements::EventTracking.record(event("job.retry_requested", job_id:, workflow_id:, user_id: user.id, failed: true))
    Achievements::EventTracking.record(event("job.retry_requested", job_id:, workflow_id:, user_id: other_user.id, failed: true))

    Achievements::Evaluation.call(event("job.closed", job_id:, workflow_id:, user_id: nil, kind: "issue",
      origin: "github_source", closure_reason: "pr_merged", pr_number: 11))

    expect(Achievements::Unlock.where(definition_key: "honor.post_fata_resurgo")).to be_empty
  end

  it "does not choose an arbitrary user when different operators reopen the same failed Job" do
    other_user = Factories.user
    job_id = 48
    Achievements::EventTracking.record(event("job.reopened", job_id:, user_id: user.id, failed: true))
    Achievements::EventTracking.record(event("job.reopened", job_id:, user_id: other_user.id, failed: true))

    Achievements::Evaluation.call(event("job.closed", job_id:, workflow_id: 148, user_id: nil, kind: "issue",
      origin: "github_source", closure_reason: "pr_merged", pr_number: 10))

    expect(Achievements::Unlock.where(definition_key: "honor.post_fata_resurgo")).to be_empty
  end

  it "awards the first successfully completed scheduled Job" do
    Achievements::Evaluation.call(event("job.closed", job_id: 815, user_id: user.id, kind: "cron",
      origin: "scheduled_tasks", closure_reason: "not_needed"))

    expect(Achievements::Unlock.find_by!(definition_key: "honor.sine_manu").subject_id).to eq(815)
  end

  it "awards the first external plugin enabled to the installation" do
    Achievements::Evaluation.call(event("plugin.enabled", plugin_name: "external_example", external: true))

    expect(Achievements::Unlock.find_by!(definition_key: "honor.socii_admissi")).to have_attributes(
      owner_key: "instance", subject_type: "installation", subject_id: 1
    )
  end

  it "awards completed ten-Job Epics and credits Architectus only to the Epic creator" do
    creator = Factories.user
    epic = Factories.epic(user: creator, origin: "operator")
    10.times do |index|
      Factories.job_record(user: creator, repository: epic.repository, epic:, issue_number: 900 + index,
        state: "closed", closure_reason: "pr_merged")
    end

    Achievements::Evaluation.call(event("epic.upserted", epic_id: epic.id, user_id: creator.id,
      state: "done", origin: "operator"))

    expect(Achievements::Unlock.find_by!(definition_key: "honor.sine_macula").subject_id).to eq(epic.id)
    expect(Achievements::Unlock.find_by!(definition_key: "honor.architectus").user_id).to eq(creator.id)
  end

  it "credits Initium only for the operator's direct core Job" do
    Achievements::Evaluation.call(event("job.closed", job_id: 816, user_id: user.id, kind: "issue",
      origin: "github_source", closure_reason: "pr_merged", pr_number: 10))
    expect(Achievements::Unlock.where(definition_key: "honor.initium")).to be_empty

    Achievements::Evaluation.call(event("job.closed", job_id: 817, user_id: user.id, kind: "direct",
      origin: "core", closure_reason: "pr_merged", pr_number: 11))
    expect(Achievements::Unlock.find_by!(definition_key: "honor.initium")).to have_attributes(
      user_id: user.id, subject_id: 817
    )
  end

  it "awards Ianitor on the approver's 100th distinct landed Job and ignores replay" do
    approver = Factories.user
    99.times do |index|
      job_id = 3_000 + index
      Achievements::EventTracking.record(event("job.approved", job_id:, user_id: user.id,
        approved_by_user_id: approver.id))
      Achievements::Evaluation.call(event("job.closed", job_id:, user_id: user.id, kind: "issue",
        origin: "github_source", closure_reason: "pr_merged", pr_number: index + 1))
    end
    expect(Achievements::Unlock.where(definition_key: "honor.ianitor")).to be_empty

    final = event("job.closed", job_id: 3_099, user_id: user.id, kind: "issue",
      origin: "github_source", closure_reason: "pr_merged", pr_number: 100)
    Achievements::EventTracking.record(event("job.approved", job_id: 3_099, user_id: user.id,
      approved_by_user_id: approver.id))
    2.times { Achievements::Evaluation.call(final) }

    expect(Achievements::Progress.find_by!(key: "approved_landings", owner_key: "user:#{approver.id}").value).to eq(100)
    expect(Achievements::Unlock.where(definition_key: "honor.ianitor", user_id: approver.id).count).to eq(1)
  end

  it "awards Imperium Automatum on a user's 100th distinct successful recurring-task Job" do
    task_id = 72
    Achievements::EventTracking.record(event("scheduled_task.created", task_id:, user_id: user.id,
      recurring: true, system: false))
    99.times do |index|
      Achievements::Evaluation.call(event("job.closed", job_id: 4_000 + index, user_id: user.id, kind: "cron",
        origin: "scheduled_tasks", scheduled_task_id: task_id, closure_reason: "not_needed"))
    end
    expect(Achievements::Unlock.where(definition_key: "honor.imperium_automatum")).to be_empty

    final = event("job.closed", job_id: 4_099, user_id: user.id, kind: "cron", origin: "scheduled_tasks",
      scheduled_task_id: task_id, closure_reason: "not_needed")
    2.times { Achievements::Evaluation.call(final) }

    expect(Achievements::Progress.find_by!(key: "recurring_successes", owner_key: "user:#{user.id}").value).to eq(100)
    expect(Achievements::Unlock.where(definition_key: "honor.imperium_automatum", user_id: user.id).count).to eq(1)
  end

  it "does not treat an external PR delivery as non-PR" do
    closed = event("job.closed", job_id: 814, user_id: nil, kind: "external_pr", origin: "github_source",
      closure_reason: "external_pr_merged", external_pr_number: 9)
    Achievements::Evaluation.call(closed)

    expect(Achievements::Unlock.where(definition_key: "honor.nulla_petitio")).to be_empty
  end

  it "uses the installation timezone and converges under replay for all 24 hours" do
    zone = ActiveSupport::TimeZone["America/Los_Angeles"]
    allow(Rails.configuration.x).to receive(:server_time_zone).and_return(zone)
    base = Time.utc(2026, 1, 2, 8)
    24.times do |hour|
      occurred_at = base + hour.hours
      closed = event("job.closed", job_id: 2_000 + hour, user_id: nil, kind: "issue", origin: "github_source",
        closure_reason: "pr_merged", pr_number: hour + 1, occurred_at:)
      Achievements::Evaluation.call(closed)
      Achievements::Evaluation.call(closed)
    end

    expect(Achievements::Progress.find_by!(key: "landing_hours").value).to eq(24)
    expect(Achievements::Unlock.where(definition_key: "honor.omnibus_horis").count).to eq(1)
  end

  it "does not observe events while disabled" do
    allow(Achievements).to receive(:enabled?).and_return(false)
    action = event("job.feedback_created", job_id: 99, user_id: user.id)
    Achievements::Subscribers.on_event(action)
    expect(Achievements::Observation.count).to eq(0)
  end


  it "counts distinct Epic creation events to the boundary and ignores replay" do
    99.times do |index|
      created = event("epic.created", epic_id: index + 1, user_id: user.id, origin: "operator")
      Achievements::Evaluation.call(created)
      Achievements::Evaluation.call(created)
    end
    expect(Achievements::Unlock.where(definition_key: "honor.res_magnae")).to be_empty

    Achievements::Evaluation.call(event("epic.created", epic_id: 100, user_id: user.id, origin: "operator"))
    expect(Achievements::Unlock.where(definition_key: "honor.res_magnae").count).to eq(1)
    expect(Achievements::Observation.where(key: "epics_created").count).to eq(100)
  end

  it "preserves bounded progress across disable and re-enable without backfill" do
    created = event("epic.created", epic_id: 1, user_id: user.id, origin: "operator")
    allow(Achievements).to receive(:enabled?).and_return(true, false, true)
    Achievements::Subscribers.on_event(created)
    Achievements::Subscribers.on_event(event("epic.created", epic_id: 2, user_id: user.id, origin: "operator"))
    Achievements::Subscribers.on_event(event("epic.created", epic_id: 3, user_id: user.id, origin: "operator"))

    expect(Achievements::Progress.find_by!(key: "epics_created").value).to eq(2)
    expect(Achievements::Observation.where(key: "epics_created").pluck(:event_key)).to contain_exactly("epic.created:1", "epic.created:3")
  end

  it "makes duplicate counter delivery idempotent at the database boundary" do
    2.times do
      Achievements::Progress.observe!(key: "test", owner_key: "instance", event_key: "same", threshold: 100)
    end

    expect(Achievements::Progress.find_by!(key: "test").value).to eq(1)
    expect(Achievements::Observation.where(key: "test").count).to eq(1)
  end
end
