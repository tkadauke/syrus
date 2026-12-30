require "rails_helper"
require_relative "../support/cadence_client"

RSpec.describe "API: /api/v1/app/cron_templates", type: :request do
  include ScheduledTasksCadenceClient

  # The very first User created in the process gets the seeded default cron
  # templates (see CronTemplate::DEFAULT_TEMPLATES). Create a throwaway user
  # up front so `user`/`other_user` below start with an empty template list.
  before { Factories.user }

  let(:user) { Factories.user }
  let(:other_user) { Factories.user }

  let(:valid_attrs) do
    {
      name: "Weekly dependency bump",
      description: "Keep dependencies moving.",
      prompt: "Bump outdated gems.",
      cron_expression: "0 9 * * 1",
      pr_pileup_policy: "skip",
      enabled: true
    }
  end

  def parse_body
    JSON.parse(response.body)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/cron_templates"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "previews cron input as a canonical RRULE schedule" do
    sign_in_as(user)

    post "/api/v1/app/cron_templates/preview_schedule", params: { schedule_input: "0 9 14 8 *" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "valid" => true,
      "schedule_expression" => "FREQ=YEARLY;BYMONTH=8;BYMONTHDAY=14;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
      "schedule_explanation" => "Every August 14 at 9:00 AM Etc/UTC"
    )
  end

  it "previews the exact UI placeholder successfully" do
    sign_in_as(user)

    post "/api/v1/app/cron_templates/preview_schedule", params: { schedule_input: "Every Monday at 9:00 AM" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("valid" => true, "schedule_explanation" => "Every Monday at 9:00 AM Etc/UTC")
  end

  it "resolves typo-heavy natural text through the LLM fallback, then validates deterministically" do
    user.update!(gemini_api_key: "AIza-test-key")
    sign_in_as(user)
    fallback_intent = { frequency: "WEEKLY", day: "monday", hour: 9, minute: 0 }
    input = "moday at 9am in tjhe mornin"
    preview_request = stub_cadence_preview(user:, input:, intent: fallback_intent.merge(confidence: "high", ambiguous: false))

    post "/api/v1/app/cron_templates/preview_schedule", params: { schedule_input: input }

    expect(preview_request).to have_been_requested.at_least_once,
      "Expected Gemini to receive the submitted schedule with the signed-in user’s key"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("valid" => true, "schedule_explanation" => "Every Monday at 9:00 AM Etc/UTC")
  end

  it "does not leak raw Ruby exception text in invalid preview responses" do
    sign_in_as(user)

    post "/api/v1/app/cron_templates/preview_schedule", params: { schedule_input: "modays at 9" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["errors"].join).not_to match(/invalid value for Integer/)
  end

  it "lists only the current user's cron templates" do
    sign_in_as(user)
    template = Factories.cron_template(**valid_attrs, user:)
    Factories.cron_template(**valid_attrs, name: "Their template", user: other_user)

    get "/api/v1/app/cron_templates"

    expect(response).to have_http_status(:ok)
    expect(parse_body["templates"]).to contain_exactly(
      include(
        "id" => template.id,
        "name" => "Weekly dependency bump",
        "cron_expression" => "0 9 * * 1",
        "pr_pileup_policy" => "skip",
        "enabled" => true,
        "applied_tasks_count" => 0
      )
    )
    expect(parse_body["pr_pileup_policies"]).to eq(ScheduledTasks::CronTemplate::PR_PILEUP_POLICIES)
    expect(parse_body).not_to have_key("repositories")
    expect(response.body).not_to include("Their template")
  end

  it "counts applied tasks without adding queries per template" do
    sign_in_as(user)
    repository = Factories.repository(user:)
    templates = []
    measure = lambda do |additional|
      additional.times do
        template = Factories.cron_template(user:, name: "Template #{templates.size}")
        templates << template
        ScheduledTasks::Task.create!(user:, repository:, cron_template: template, kind: "cron",
          **valid_attrs.slice(:name, :prompt, :cron_expression, :pr_pileup_policy))
      end

      budget = capture_performance_budget { get "/api/v1/app/cron_templates" }
      expect(parse_body.fetch("templates").pluck("id")).to match_array(templates.map(&:id))
      expect(parse_body.fetch("templates").pluck("applied_tasks_count")).to all(eq(1))
      budget.fetch(:queries).grep(/\bscheduled_tasks\b/i).size
    end

    one = measure.call(1)
    expect(measure.call(9)).to be <= one
  end

  it "shows a template with active repositories and applied tasks" do
    sign_in_as(user)
    template = Factories.cron_template(**valid_attrs, user:)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    archived_repository = Factories.repository(user: user, owner: "acme", name: "archived", archived_at: Time.current)
    task = ScheduledTasks::Task.create!(
      user: user,
      repository: repository,
      cron_template: template,
      kind: "cron",
      name: "Weekly task",
      prompt: "Do it.",
      cron_expression: "0 9 * * 1",
      pr_pileup_policy: "skip",
      last_fired_at: Time.utc(2026, 5, 30, 12)
    )

    get "/api/v1/app/cron_templates/#{template.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("template", "prompt")).to eq("Bump outdated gems.")
    expect(body["repositories"]).to contain_exactly(
      include(
        "id" => repository.id,
        "slug" => "acme/widgets",
        "new_scheduled_task_path" => "/repositories/#{repository.id}/scheduled_tasks/new?from_template=#{template.id}"
      )
    )
    expect(body["repositories"].map { |row| row["id"] }).not_to include(archived_repository.id)
    expect(body["applied_tasks"]).to contain_exactly(
      include(
        "id" => task.id,
        "name" => "Weekly task",
        "state" => "scheduled",
        "repository_slug" => "acme/widgets",
        "last_fired_at" => "2026-05-30T12:00:00Z",
        "scheduled_task_path" => "/scheduled_tasks/#{task.id}",
        "repository_path" => repository_path(repository)
      )
    )
  end

  it "creates a template" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/cron_templates", params: { cron_template: valid_attrs }
    }.to change { ScheduledTasks::CronTemplate.where(user_id: user.id).count }.by(1)

    expect(response).to have_http_status(:created)
    template = ScheduledTasks::CronTemplate.where(user_id: user.id).last
    expect(template.name).to eq("Weekly dependency bump")
    expect(parse_body["message"]).to eq("Template created.")
    expect(parse_body.dig("template", "id")).to eq(template.id)
  end

  it "creates and serializes a skill template" do
    sign_in_as(user)
    repository = Factories.repository(user: user)

    post "/api/v1/app/cron_templates", params: { cron_template: valid_attrs.merge(
      prompt: "", skill_name: "investigate", skill_args: { question: "Find the cause" }, validation_repository_id: repository.id
    ) }

    expect(response).to have_http_status(:created)
    expect(parse_body["template"]).to include(
      "prompt" => "",
      "skill_name" => "investigate",
      "skill_args" => { "question" => "Find the cause" }
    )
  end

  it "rejects invalid skill arguments at template creation" do
    sign_in_as(user)
    repository = Factories.repository(user: user)

    [
      [ "investigate", {} ],
      [ "investigate", { question: "Why?", unexpected: "value" } ],
      [ "explain-failing-ci", { job_id: "not-an-integer" } ]
    ].each do |skill_name, skill_args|
      post "/api/v1/app/cron_templates", params: { cron_template: valid_attrs.merge(
        prompt: "", skill_name: skill_name, skill_args: skill_args, validation_repository_id: repository.id
      ) }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    end
  end

  it "rejects an unknown skill at template creation" do
    sign_in_as(user)
    repository = Factories.repository(user: user)

    post "/api/v1/app/cron_templates", params: { cron_template: valid_attrs.merge(
      prompt: "", skill_name: "missing-skill", skill_args: {}, validation_repository_id: repository.id
    ) }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
  end

  it "requires an authorized repository context for skill templates" do
    sign_in_as(user)
    inaccessible_repository = Factories.repository(user: other_user)

    post "/api/v1/app/cron_templates", params: { cron_template: valid_attrs.merge(
      prompt: "", skill_name: "investigate", skill_args: { question: "Why?" }, validation_repository_id: inaccessible_repository.id
    ) }

    expect(response).to have_http_status(:not_found)
  end

  it "returns validation errors" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/cron_templates",
           params: { cron_template: valid_attrs.merge(cron_expression: "not cron") }
    }.not_to change { ScheduledTasks::CronTemplate.where(user_id: user.id).count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
  end

  it "updates a template" do
    sign_in_as(user)
    template = Factories.cron_template(**valid_attrs, user:)

    patch "/api/v1/app/cron_templates/#{template.id}", params: {
      cron_template: { prompt: "Updated prompt.", enabled: false }
    }

    expect(response).to have_http_status(:ok)
    expect(template.reload.prompt).to eq("Updated prompt.")
    expect(template.enabled).to be(false)
    expect(parse_body["message"]).to eq("Template updated.")
  end

  it "rejects invalid skill arguments when editing a template" do
    sign_in_as(user)
    repository = Factories.repository(user: user)
    template = Factories.cron_template(**valid_attrs, user:)

    patch "/api/v1/app/cron_templates/#{template.id}", params: {
      cron_template: {
        prompt: "", skill_name: "investigate", skill_args: {},
        validation_repository_id: repository.id
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    expect(template.reload.skill_name).to be_nil
  end

  it "switches a template from skill mode to prompt mode without retaining arguments" do
    sign_in_as(user)
    repository = Factories.repository(user: user)
    template = Factories.cron_template(**valid_attrs.merge(
      user: user, prompt: nil, skill_name: "investigate", skill_args: { "question" => "Why?" },
      skill_validation_repository: repository
    ))

    patch "/api/v1/app/cron_templates/#{template.id}", params: {
      cron_template: { prompt: "Updated prompt.", skill_name: "", skill_args: {}, validation_repository_id: repository.id }
    }

    expect(response).to have_http_status(:ok)
    expect(template.reload).to have_attributes(prompt: "Updated prompt.", skill_name: "", skill_args: {})
  end

  it "deletes a template" do
    sign_in_as(user)
    template = Factories.cron_template(**valid_attrs, user:)

    expect {
      delete "/api/v1/app/cron_templates/#{template.id}"
    }.to change { ScheduledTasks::CronTemplate.where(user_id: user.id).count }.by(-1)

    expect(response).to have_http_status(:no_content)
    expect(response.body).to be_empty
  end

  it "does not allow managing another user's template" do
    sign_in_as(user)
    template = Factories.cron_template(**valid_attrs, user: other_user)

    patch "/api/v1/app/cron_templates/#{template.id}", params: {
      cron_template: { prompt: "hijack" }
    }

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("not_found")
    expect(template.reload.prompt).to eq("Bump outdated gems.")
  end
end
