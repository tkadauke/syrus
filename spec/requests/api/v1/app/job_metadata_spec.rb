require "rails_helper"
require "support/app_user_broadcasts"

RSpec.describe "App API job metadata commands", :app_events, type: :request do
  include AppUserBroadcasts

  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job_record(repository: repo, issue_number: 42, issue_title: "Repair the forum") }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)
  def app_job_path(path) = "/api/v1/app/jobs/#{job.id}#{path}"

  it "adds and removes tags for one of the current user's jobs" do
    events = user_broadcasts(user) do
      expect {
        post app_job_path("/tags"), params: { tag_name: "theme:cleanup" }, as: :json
      }.to change { user.tags.count }.by(1)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("tags"))
    )

    tag = user.tags.find_by!(name: "theme:cleanup")
    expect(response).to have_http_status(:ok)
    expect(job.reload.tags).to contain_exactly(tag)
    expect(parse_body).to include(
      "message" => I18n.t("api.job_metadata.tag_added"),
      "tags" => [ include("id" => tag.id, "name" => "theme:cleanup", "color" => "gray") ]
    )

    events = user_broadcasts(user) do
      delete app_job_path("/tags/#{tag.id}"), as: :json
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("tags"))
    )

    expect(response).to have_http_status(:ok)
    expect(job.reload.tags).to be_empty
    expect(parse_body).to include("message" => I18n.t("api.job_metadata.tag_removed"), "tags" => [])
  end

  it "adds and removes manual dependencies" do
    target = Factories.job_record(repository: repo, issue_number: 41, issue_title: "Prepare marble")
    events = user_broadcasts(user) do
      expect {
        post app_job_path("/dependencies"), params: { dependency_target: "job:#{target.id}" }, as: :json
      }.to change { job.dependencies.count }.by(1)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("dependencies"))
    )

    dependency = job.reload.dependencies.sole
    expect(response).to have_http_status(:ok)
    expect(dependency).to be_manual
    expect(dependency.created_by_user).to eq(user)
    expect(parse_body).to include(
      "message" => I18n.t("api.job_metadata.dependency_added"),
      "dependencies" => [ include("id" => dependency.id, "depends_on_job_id" => target.id, "manual" => true) ]
    )

    events = user_broadcasts(user) do
      delete app_job_path("/dependencies/#{dependency.id}"), as: :json
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("dependencies"))
    )

    expect(response).to have_http_status(:ok)
    expect(job.reload.dependencies).to be_empty
    expect(parse_body).to include("message" => I18n.t("api.job_metadata.dependency_removed"), "dependencies" => [])
  end

  it "allows repository collaborators to see dependency options" do
    writer = Factories.user
    reader = Factories.user
    repo.repository_memberships.create!(user: writer, role: "write")
    repo.repository_memberships.create!(user: reader, role: "read")
    issue_target = Factories.job_record(repository: repo, issue_number: 41, issue_title: "Prepare marble")
    direct_target = Factories.job_record(repository: repo, kind: "direct", issue_number: nil, issue_title: "One-off cleanup")
    epic = Factories.epic(user: user, repository: repo, title: "Platform migration")

    [ writer, reader ].each do |actor|
      sign_in_as(actor)

      get app_job_path("/dependency_options"), as: :json

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["dependency_target_options"]).to include(
        include("value" => "issue:#{repo.id}:#{issue_target.issue_number}"),
        include("value" => "job:#{direct_target.id}")
      )
      expect(body["epic_dependency_target_options"]).to include(include("value" => epic.id))
    end
  end

  it "searches and bounds dependency job options" do
    matching = Factories.job_record(repository: repo, issue_number: 41, issue_title: "Prepare marble")
    Factories.job_record(repository: repo, issue_number: 40, issue_title: "Unrelated work")

    get app_job_path("/dependency_options"), params: { q: "marble", limit: 1 }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body["dependency_target_options"]).to contain_exactly(include("value" => "issue:#{repo.id}:#{matching.issue_number}"))
  end

  it "finds dependency job options by Job slug and ranks an exact slug first" do
    target = Factories.job_record(repository: repo, issue_number: 41, issue_title: "Prepare marble")
    newer = Factories.job_record(repository: repo, issue_number: 42, issue_title: "Newer work")

    [ target.slug, target.slug.downcase ].each do |query|
      get app_job_path("/dependency_options"), params: { q: query }, as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["dependency_target_options"].first).to include("value" => "issue:#{repo.id}:#{target.issue_number}")
    end

    expect(newer.slug).not_to eq(target.slug)
  end

  it "does not allow repository write collaborators to add dependencies to another owner's job" do
    writer = Factories.user
    repo.repository_memberships.create!(user: writer, role: "write")
    target = Factories.job_record(repository: repo, issue_number: 41, issue_title: "Prepare marble")
    issue_target = Factories.job_record(repository: repo, issue_number: 40, issue_title: "Survey the hill")
    epic = Factories.epic(user: user, repository: repo, title: "Platform migration")
    sign_in_as(writer)

    post app_job_path("/dependencies"), params: { dependency_target: "job:#{target.id}" }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(job.reload.dependencies).to be_empty

    post app_job_path("/dependencies"), params: { dependency_target: "issue:#{repo.id}:#{issue_target.issue_number}" }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(job.reload.dependencies).to be_empty

    post app_job_path("/epic_dependencies"), params: { depends_on_epic_id: epic.id }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(job.reload.dependencies).to be_empty
  end

  it "does not allow removing parsed dependencies" do
    target = Factories.job_record(repository: repo, issue_number: 41)
    dependency = job.dependencies.create!(depends_on_job: target, source: "parsed")

    delete app_job_path("/dependencies/#{dependency.id}"), as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_metadata.parsed_dependency_retained"))
    expect(job.reload.dependencies).to contain_exactly(dependency)
  end

  it "adds and removes manual epic dependencies" do
    epic = Factories.epic(user: user, repository: repo, title: "Platform migration")
    events = user_broadcasts(user) do
      expect {
        post app_job_path("/epic_dependencies"), params: { depends_on_epic_id: epic.id }, as: :json
      }.to change { job.dependencies.count }.by(1)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("dependencies"))
    )

    dependency = job.reload.dependencies.sole
    expect(response).to have_http_status(:ok)
    expect(dependency).to be_manual
    expect(dependency.depends_on_epic).to eq(epic)
    expect(dependency.created_by_user).to eq(user)
    expect(parse_body).to include(
      "message" => I18n.t("api.job_metadata.epic_dependency_added"),
      "dependencies" => [ include("depends_on_epic_id" => epic.id, "manual" => true) ]
    )

    events = user_broadcasts(user) do
      delete app_job_path("/epic_dependencies/#{epic.id}"), as: :json
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("dependencies"))
    )

    expect(response).to have_http_status(:ok)
    expect(job.reload.dependencies).to be_empty
    expect(parse_body).to include("message" => I18n.t("api.job_metadata.epic_dependency_removed"), "dependencies" => [])
  end

  it "returns 404 when the epic is not found for the current user" do
    post app_job_path("/epic_dependencies"), params: { depends_on_epic_id: 99_999 }, as: :json

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_metadata.epic_not_found"))
  end

  it "returns 404 when the epic dependency to remove is not found" do
    epic = Factories.epic(user: user, repository: repo, title: "Nonexistent dep")

    delete app_job_path("/epic_dependencies/#{epic.id}"), as: :json

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_metadata.epic_dependency_not_found"))
  end

  it "lets admins override dependency gates and start pending work" do
    prerequisite = Factories.job_record(user: user, repository: repo, issue_number: 41)
    target = Factories.job(user: user, repository: repo, issue_number: 42, issue_body: "Depends-on: #41")
    user.update!(global_role: "admin")
    expect(target.runs).to be_empty
    events = user_broadcasts(user) do
      expect {
        post "/api/v1/app/admin/jobs/#{target.id}/dependencies/override", as: :json
      }.to have_enqueued_job(RunJob)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => target.id, "changed" => include("dependencies"))
    )

    expect(response).to have_http_status(:ok)
    expect(target.reload.dependencies_overridden_by_user).to eq(user)
    expect(target.runs.count).to eq(1)
    expect(parse_body.dig("job", "dependencies_overridden_by_user_id")).to eq(user.id)
    expect(prerequisite).to be_present
  end

  it "blocks dependency override for non-admin users" do
    user.update!(global_role: "user")

    post "/api/v1/app/admin/jobs/#{job.id}/dependencies/override", as: :json

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "does not route dependency override through the non-admin app namespace" do
    user.update!(global_role: "admin")

    post app_job_path("/dependencies/override"), as: :json

    expect(response).to have_http_status(:not_found)
  end

  it "updates stack base" do
    events = user_broadcasts(user) do
      patch app_job_path("/stack_base"), params: { stack_base: "main" }, as: :json
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("stack_base"))
    )

    expect(response).to have_http_status(:ok)
    expect(job.reload.stack_base).to eq("main")
    expect(parse_body).to include("message" => I18n.t("api.job_metadata.stack_base_updated"))
    expect(parse_body.dig("job", "stack_base")).to eq("main")
  end

  it "marks invalid jobs valid and queues them" do
    invalid = Factories.job_record(user: user, repository: repo, issue_number: 50, issue_title: "Rebuild the aqueduct")
    invalid.update!(
      state: "closed",
      closure_reason: "duplicate",
      finished_at: Time.current,
      validity: "duplicate",
      invalidation_reason: "Already covered.",
      invalidation_evidence: [ "https://github.com/acme/widgets/issues/2" ]
    )
    events = user_broadcasts(user) do
      expect {
        post "/api/v1/app/jobs/#{invalid.id}/mark_valid", as: :json
      }.to change { invalid.reload.state }.from("closed").to("queued")
        .and change { invalid.runs.count }.from(0).to(1)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => invalid.id, "changed" => include("validity", "state"))
    )

    expect(response).to have_http_status(:ok)
    expect(invalid.validity).to eq("valid")
    expect(invalid.invalidation_reason).to be_nil
    expect(invalid.invalidation_evidence).to eq([])
    expect(parse_body).to include("message" => I18n.t("api.job_metadata.marked_valid"))
  end

  it "does not expose another user's job" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_record(repository: other_repo, issue_number: 99)

    post "/api/v1/app/jobs/#{other_job.id}/tags", params: { tag_name: "theme:private" }, as: :json

    expect(response).to have_http_status(:not_found)
    expect(other_job.tags).to be_empty
  end

  it "localizes metadata responses in German and Latin" do
    user.update!(locale: "de")

    post app_job_path("/tags"), params: { tag_name: "lokalisiert" }, as: :json
    expect(parse_body["message"]).to eq(I18n.t("api.job_metadata.tag_added", locale: :de))

    user.update!(locale: "la")
    delete app_job_path("/dependencies/999999"), as: :json
    expect(parse_body.dig("error", "code")).to eq("not_found")
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.job_metadata.dependency_not_found", locale: :la))
  end

  it "localizes shared authorization failures without changing the error code" do
    reader = Factories.user(locale: "la")
    repo.repository_memberships.create!(user: reader, role: "read")
    sign_in_as(reader)

    post app_job_path("/tags"), params: { tag_name: "forbidden" }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(parse_body.dig("error", "message")).to eq(
      "Solus dominus Job, membrum Repository cum accessu scribendi, vel administrator hanc actionem facere potest."
    )
  end
end
