require "rails_helper"

RSpec.describe "Schedule actions", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:, owner: "acme", name: "widgets") }
  let(:attrs) { { user:, name: "Monday", cron_expression: "0 9 * * 1", prompt: "Review changes", pr_pileup_policy: "skip" } }
  let!(:task) { ScheduledTasks::Task.create!(**attrs, repository:, kind: "cron", schedule_timezone: "Europe/Berlin") }
  let!(:template) { ScheduledTasks::CronTemplate.create!(**attrs) }

  before { sign_in_as(user) }

  def read(command = nil, **context)
    body = { account: user.id, provider: "scheduled_tasks.schedules", route: "/scheduled_tasks", selection: [], command:, query: "Monday" }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(context), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def execute(command, target, account: user.id)
    post "/api/v1/app/scheduled_tasks/actions", params: { account:, command:, target: }, as: :json
  end

  it "limits choices to the owner and writable repository and checks state and revision at execution" do
    other = Factories.user
    ScheduledTasks::Task.create!(**attrs, user: other, repository:, kind: "cron")
    expect(read("pause").pluck("id")).to eq([ task.id.to_s ])
    target = read("pause").first
    expect(read(current: target).pluck("key")).to include("pause", "edit", "preview", "delete", "duplicate", "run", "new", "newTemplate")
    expect(read("resume")).to be_empty
    execute("pause", target, account: other.id)
    expect(response).to have_http_status(:conflict)
    expect(task.reload).to be_active
    execute("pause", target)
    expect(response).to have_http_status(:ok)
    expect(task.reload).to be_paused
    execute("resume", target)
    expect(response).to have_http_status(:conflict)
    expect(task.reload).to be_paused
    execute("resume", read("resume").first)
    expect(task.reload).to be_active
    execute("delete", read("delete").first)
    expect(task.reload).to be_archived
    expect(read("edit")).to be_empty
  end

  it "previews the saved cadence and prepares a distinct unsaved copy in the same repository" do
    target = read("duplicate").first
    execute("preview", target)
    expect(response.parsed_body.fetch("runs")).to be_present
    expect(response.parsed_body.fetch("runs").map { |time| Time.iso8601(time).in_time_zone("Europe/Berlin").hour }).to all(eq(9))
    get "/api/v1/app/repositories/#{repository.id}/scheduled_tasks/new", params: { duplicate: task.id, revision: target["revision"] }
    expect(response.parsed_body.fetch("task")).to include("id" => nil, "prompt" => task.prompt, "schedule_timezone" => "Europe/Berlin",
      "schedule_expression" => task.schedule_expression)
    draft = response.parsed_body.fetch("task").merge("name" => "A copy",
      "action_source" => { account: user.id, duplicate: task.id, revision: target["revision"] })
    post "/api/v1/app/repositories/#{repository.id}/scheduled_tasks", params: { scheduled_task: draft }, as: :json
    expect(response).to have_http_status(:created)
    copy = ScheduledTasks::Task.find(response.parsed_body.dig("task", "id"))
    expect(copy).not_to eq(task)
    expect(copy.schedule_expression).to eq(task.schedule_expression)
    expect(copy.schedule_timezone).to eq(task.schedule_timezone)
    task.update!(name: "Changed")
    post "/api/v1/app/repositories/#{repository.id}/scheduled_tasks", params: { scheduled_task: draft }, as: :json
    expect(response).to have_http_status(:conflict)
    execute("duplicate", target)
    expect(response).to have_http_status(:conflict)
  end

  it "copies a resolved assisted cadence without a fallback service and parses an edited cadence normally" do
    source = ScheduledTasks::Task.create!(**attrs, repository:, kind: "cron", cron_expression: nil,
      schedule_input: "moday at 9am in tjhe mornin", schedule_timezone: "Europe/Berlin",
      structured_intent: { frequency: "WEEKLY", day: "monday", hour: 9, minute: 0 })
    target = read("duplicate").find { |row| row["id"] == source.id.to_s }
    path = "/api/v1/app/repositories/#{repository.id}/scheduled_tasks"
    get "#{path}/new", params: { duplicate: source.id, revision: target.fetch("revision") }
    draft = response.parsed_body.fetch("task").merge("name" => "Copy",
      "action_source" => { account: user.id, duplicate: source.id, revision: target.fetch("revision") })
    # The user has no provider credentials. Only the locked source can supply the saved rule.
    draft.delete("schedule_expression")
    post path, params: { scheduled_task: draft }, as: :json
    expect(response).to have_http_status(:created)
    copy = ScheduledTasks::Task.find(response.parsed_body.dig("task", "id"))
    expect(copy).to have_attributes(schedule_input: source.schedule_input, schedule_expression: source.schedule_expression,
      schedule_timezone: source.schedule_timezone)

    post path, params: { scheduled_task: draft.merge("schedule_input" => "0 11 * * 5") }, as: :json
    expect(response).to have_http_status(:created)
    expect(ScheduledTasks::Task.find(response.parsed_body.dig("task", "id")).schedule_explanation).to eq("Every Friday at 11:00 AM Europe/Berlin")
  end

  it "explains an exhausted manual window and looks beyond a full page of blocked matches" do
    freeze_time do
      task.update!(last_fired_at: Time.current)
      expect(read).to include(include("key" => "run", "disabled" => be_present))
      # Fill the remaining slots in the 40-result picker with the same name.
      39.times { ScheduledTasks::Task.create!(**attrs, repository:, kind: "cron", last_fired_at: Time.current) }
      eligible = ScheduledTasks::Task.create!(**attrs, repository:, kind: "cron")
      expect(read("run").pluck("id")).to eq([ eligible.id.to_s ])
    end
  end

  it "checks template ownership, identity and revision across preview, edit and deletion" do
    target = read("editTemplate").find { |row| row["id"] == template.id.to_s }
    execute("previewTemplate", target)
    expect(response.parsed_body.fetch("runs")).to be_present
    execute("deleteTemplate", read("edit").first)
    expect(response).to have_http_status(:conflict)
    execute("deleteTemplate", target)
    expect(ScheduledTasks::CronTemplate.exists?(template.id)).to be(false)
  end

  it "checks edits a second time at save and refuses a stale editor" do
    target = read("edit").first
    execute("edit", target)
    expect(response).to have_http_status(:ok)
    source = { account: user.id, revision: target["revision"] }
    patch "/api/v1/app/scheduled_tasks/#{task.id}", params: { scheduled_task: { action_source: source, name: "Renamed" } }, as: :json
    expect(response).to have_http_status(:ok)
    patch "/api/v1/app/scheduled_tasks/#{task.id}", params: { scheduled_task: { action_source: source, name: "Stale" } }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(task.reload.name).to eq("Renamed")

    source[:revision] = read("editTemplate").find { |row| row["id"] == template.id.to_s }.fetch("revision")
    patch "/api/v1/app/cron_templates/#{template.id}", params: { cron_template: { action_source: source, name: "Reusable" } }, as: :json
    expect(template.reload.name).to eq("Reusable")
    patch "/api/v1/app/cron_templates/#{template.id}", params: { cron_template: { action_source: source, name: "Stale" } }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "withdraws follow-up discovery and rejects an open draft when Calendar is disabled" do
    calendar = PluginRecord.find_by!(name: "calendar")
    calendar.update!(enabled: true)
    expect(read.pluck("key")).to include("followUp")
    input = { kind: "one_shot", name: "Follow up", prompt: "Check progress", fire_at: 2.days.from_now.iso8601,
      pr_pileup_policy: "skip", action_source: { account: user.id, follow_up: true } }
    path = "/api/v1/app/repositories/#{repository.id}/scheduled_tasks"
    post path, params: { scheduled_task: input }, as: :json
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("task", "kind")).to eq("one_shot")
    calendar.update!(enabled: false)
    expect(read.pluck("key")).not_to include("followUp")
    post path, params: { scheduled_task: input }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "rejects another person's exact target even when the actor can write the repository" do
    other = Factories.user
    foreign = ScheduledTasks::Task.create!(**attrs, user: other, repository:, kind: "cron")
    target = { type: "scheduled_task", id: foreign.id.to_s, revision: foreign.updated_at.utc.iso8601(6) }
    expect(read(current: target).pluck("key")).not_to include("pause")
    execute("pause", target)
    expect(response).to have_http_status(:conflict)
    expect(foreign.reload).to be_active
  end

  context "with a non-admin collaborator" do
    let(:owner) { Factories.user }
    let(:user) do
      owner # The first account is automatically an administrator.
      Factories.user(global_role: "user")
    end
    let(:repository) do
      repo = Factories.repository(user: owner)
      repo.repository_memberships.create!(user:, role: "write")
      repo
    end

    it "keeps lookup query cost flat across writable repositories" do
      read("edit")
      small = capture_performance_budget { read("edit") }
      more = 6.times.map do |index|
        repo = Factories.repository(user: owner, name: "extra-#{index}")
        repo.repository_memberships.create!(user:, role: "write")
        ScheduledTasks::Task.create!(**attrs, repository: repo, kind: "cron")
      end
      large = capture_performance_budget do
        expect(read("edit").pluck("id")).to include(*more.map { |item| item.id.to_s })
      end
      # Allow a separate preload or request bookkeeping, but no per-result permission reads.
      expect(large[:sql_count]).to be <= small[:sql_count] + 2
    end

    it "hides repository actions and rejects the previously picked schedule" do
      target = read("pause").first
      expect(target).to be_present
      repository.repository_memberships.find_by!(user:).update!(role: "read")
      expect(read(route: "/repositories/#{repository.id}/scheduled_tasks").pluck("key")).not_to include("new", "pause")
      execute("pause", target)
      expect(response).to have_http_status(:conflict)
      expect(task.reload).to be_active
    end
  end

  it "withdraws the owner between lookup and execution" do
    target = read("pause").first
    PluginRecord.find_by!(name: "scheduled_tasks").update!(enabled: false)
    execute("pause", target)
    expect(response).not_to be_successful
    expect(task.reload).to be_active
  end

  it "fires once, then rejects the old choice" do
    target = read("run").first
    execute("run", target)
    expect(response).to have_http_status(:ok)
    expect(task.jobs).to be_present
    execute("run", target)
    expect(response).to have_http_status(:conflict)
    expect(read("run")).to be_empty
    current = read("preview").first
    expect(read(current: current)).to include(include("key" => "run", "disabled" => be_present))
  end
end
