require "rails_helper"

RSpec.describe OperatorBriefing::Payload do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)
  end

  def payload_queries(pattern)
    queries = []
    subscriber = lambda do |*, event|
      queries << event[:sql] if event[:name] != "SCHEMA" && event[:sql].match?(pattern)
    end
    payload = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      described_class.new(user: user).as_json
    end
    yield payload.fetch(:repositories) if block_given?
    queries
  end

  it "seeds disabled subscriptions for visible repositories" do
    payload = described_class.new(user: user).as_json

    expect(payload[:subscriptions].map { |row| row[:repository][:slug] }).to include(repository.slug)
    expect(payload[:subscriptions].find { |row| row[:repository][:slug] == repository.slug }[:enabled]).to eq(false)
    expect(payload[:repositories].map { |row| row[:repository][:slug] }).not_to include(repository.slug)
  end

  it "serializes the live briefing and archived history" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    live_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    live = OperatorBriefing::Briefing.create!(job: live_job, owner_user: user, repository: repository, window_start: 1.day.ago, window_end: Time.current)
    live.revisions.create!(
      revision_number: 1,
      generated_at: Time.current,
      content_blocks: [ { "kind" => "narrative", "payload" => { "text" => "Old live text" } } ]
    )
    live.revisions.create!(
      revision_number: 2,
      generated_at: Time.current,
      content_blocks: [ { "kind" => "narrative", "payload" => { "text" => "Live text" } } ]
    )

    archived_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    archived_job.close_with_reason!("briefing_superseded") if archived_job.may_close?
    archived = OperatorBriefing::Briefing.create!(job: archived_job, owner_user: user, repository: repository, window_start: 3.days.ago, window_end: 2.days.ago)
    archived.revisions.create!(
      revision_number: 1,
      generated_at: 2.days.ago,
      content_blocks: [ { "kind" => "narrative", "payload" => { "text" => "Old text" } } ]
    )

    repo_payload = described_class.new(user: user).as_json[:repositories].sole

    expect(repo_payload[:current][:id]).to eq(live.id)
    expect(repo_payload[:current][:slug]).to eq("BRIEFING-#{live.id}")
    expect(repo_payload[:current][:latest_revision][:revision_number]).to eq(2)
    expect(repo_payload[:current][:latest_revision][:content_blocks].first.dig("payload", "text")).to eq("Live text")
    expect(repo_payload[:history].first[:id]).to eq(archived.id)
    expect(repo_payload[:history].first[:slug]).to eq("BRIEFING-#{archived.id}")
    expect(repo_payload[:history].first).not_to have_key(:latest_revision)
  end

  it "loads only the maximum revision for each current briefing" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    live_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    live = OperatorBriefing::Briefing.create!(job: live_job, owner_user: user, repository: repository, window_start: 1.day.ago, window_end: Time.current)
    3.times do |index|
      live.revisions.create!(revision_number: index + 1, generated_at: Time.current, content_blocks: [])
    end

    single = payload_queries(/FROM ["`]?operator_briefing_revisions/i)
    3.times do |index|
      repo = Factories.repository(user: user, owner: "acme", name: "live-#{index}")
      OperatorBriefing::BriefingSubscription.create!(user: user, repository: repo, enabled: true)
      job = Factories.job_record(user: user, repository: repo, kind: "briefing_generate", issue_number: nil)
      briefing = OperatorBriefing::Briefing.create!(job: job, owner_user: user, repository: repo, window_start: 1.day.ago, window_end: Time.current)
      2.times { |i| briefing.revisions.create!(revision_number: i + 1, generated_at: Time.current, content_blocks: []) }
    end

    loaded = 0
    subscriber = lambda do |*, event|
      loaded += event[:record_count] if event[:class_name] == OperatorBriefing::BriefingRevision.name
    end
    many = ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") do
      payload_queries(/FROM ["`]?operator_briefing_revisions/i) do |rows|
        expect(rows.map { |row| row.dig(:current, :latest_revision, :revision_number) }).to match_array([ 3, 2, 2, 2 ])
        expect(loaded).to eq(rows.size)
      end
    end
    expect(single).not_to be_empty
    expect(many).not_to be_empty
    expect(many.size).to be <= single.size
  end

  it "limits archived history in SQL" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    (OperatorBriefing::Payload::HISTORY_LIMIT + 2).times do |index|
      archived_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
      archived_job.close_with_reason!("briefing_superseded") if archived_job.may_close?
      OperatorBriefing::Briefing.create!(
        job: archived_job,
        owner_user: user,
        repository: repository,
        window_start: (index + 2).days.ago,
        window_end: (index + 1).days.ago,
        created_at: index.hours.ago
      )
    end

    loaded = 0
    subscriber = lambda do |*, event|
      loaded += event[:record_count] if event[:class_name] == OperatorBriefing::Briefing.name
    end
    payload = ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") do
      described_class.new(user: user).as_json
    end

    history = payload[:repositories].sole.fetch(:history)
    expect(history.size).to eq(described_class::HISTORY_LIMIT)
    expect(loaded).to eq(history.size), "archived briefings beyond the history limit were loaded"
  end

  it "computes repository activity status without per-repository generators" do
    quiet_repository = Factories.repository(user: user, owner: "acme", name: "quiet")
    active_repository = Factories.repository(user: user, owner: "acme", name: "active")
    OperatorBriefing::BriefingSubscription.seed_for_user!(user, enabled: true)

    [ quiet_repository, active_repository ].each do |repo|
      archived_job = Factories.job_record(user: user, repository: repo, kind: "briefing_generate", issue_number: nil, priority: "low")
      archived_job.close_with_reason!("briefing_superseded") if archived_job.may_close?
      archived_job.update_columns(finished_at: 2.days.ago)
      OperatorBriefing::Briefing.create!(job: archived_job, owner_user: user, repository: repo, window_start: 3.days.ago, window_end: 2.days.ago)
    end
    Factories.job_record(user: user, repository: active_repository, kind: "direct", priority: "low", issue_number: nil, created_at: 1.hour.ago, updated_at: 1.hour.ago)

    statuses = described_class.new(user: user).as_json[:repositories].index_by { |row| row[:repository][:slug] }.transform_values { |row| row[:status][:kind] }

    expect(statuses.fetch(quiet_repository.slug)).to eq("no_activity")
    expect(statuses.fetch(active_repository.slug)).to eq("ready")
  end

  it "aggregates activity timestamps when a repository has no briefing anchor" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    3.times do
      Factories.job_record(user: user, repository: repository, kind: "direct", priority: "low", issue_number: nil)
    end

    activity = /FROM ["`]?(?:jobs|workflows)\b/i
    single = payload_queries(activity)
    extra = 3.times.map do |index|
      repo = Factories.repository(user: user, owner: "acme", name: "active-#{index}")
      OperatorBriefing::BriefingSubscription.create!(user: user, repository: repo, enabled: true)
      Factories.job_with_run(user: user, repository: repo)
      repo
    end

    many = payload_queries(activity) do |rows|
      expect(rows.map { |row| row.dig(:repository, :id) }).to match_array([ repository.id, *extra.map(&:id) ])
      expect(rows.map { |row| row.dig(:status, :kind) }).to all(eq("ready"))
    end
    expect(many.size).to be <= single.size
    %w[jobs workflows].each do |table|
      expect(many).to include(match(/FROM ["`]?#{table}\b.*GROUP BY/im))
    end
  end

  it "resolves artifact content blocks against existing workflow typed artifacts" do
    OperatorBriefing::BriefingSubscription.create!(user: user, repository: repository, enabled: true)
    live_job = Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low")
    source_workflow = Workflow.create!(job: live_job, user: user, trigger_kind: "initial", agent_provider: user.agent_provider)
    source_workflow.set_typed_artifact!(type: "rails_schema_erd", title: "Schema ERD", payload: { "tables" => [] }, renderer_type: "erd_diagram")
    live = OperatorBriefing::Briefing.create!(job: live_job, owner_user: user, repository: repository, window_start: 1.day.ago, window_end: Time.current)
    live.revisions.create!(
      revision_number: 1,
      generated_at: Time.current,
      content_blocks: [ { "kind" => "artifact", "payload" => { "workflow_id" => source_workflow.id, "type" => "rails_schema_erd" } } ]
    )

    block = described_class.new(user: user).as_json[:repositories].sole[:current][:latest_revision][:content_blocks].sole

    expect(block.dig("payload", "artifact")).to include(
      "type" => "rails_schema_erd",
      "title" => "Schema ERD",
      "renderer_type" => "erd_diagram"
    )
  end
end
