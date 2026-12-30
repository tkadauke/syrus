require "rails_helper"

RSpec.describe "API: /api/v1/app/repositories/:repository_id/skills", type: :request do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }

  def parse_body
    JSON.parse(response.body)
  end

  def stub_repo_local_tree(paths)
    stub_repository_content(repository, files: paths.index_with(""))
  end

  def stub_local_skill(name, description: "Does a thing.", parameters: [])
    frontmatter = { "description" => description, "parameters" => parameters }.to_yaml
    stub_repository_content(repository, files: { ".syrus/skills/#{name}/SKILL.md" => "#{frontmatter}---\ndo it" })
  end

  describe "GET index" do
    it "401s with a JSON error when signed out" do
      get "/api/v1/app/repositories/#{repository.id}/skills"

      expect(response).to have_http_status(:unauthorized)
      expect(parse_body.dig("error", "code")).to eq("unauthorized")
    end

    it "lists the built-in skill when the repo has no .syrus/skills overrides" do
      stub_repo_local_tree([])
      sign_in_as(user)

      get "/api/v1/app/repositories/#{repository.id}/skills"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("skills").pluck("name")).to eq(Skills::Registry.values.sort)
      expect(parse_body.fetch("skills")).to all(include("source" => "built_in", "shadows_built_in" => false))
      investigate = parse_body["skills"].find { |s| s["name"] == "investigate" }
      expect(investigate["source"]).to eq("built_in")
      expect(investigate["shadows_built_in"]).to eq(false)
      expect(investigate["parameters"]).to eq(
        [ { "key" => "question", "type" => "string", "required" => true, "label" => "Question",
            "options" => nil, "default" => nil, "depends_on" => nil } ]
      )
    end

    it "reflects a repo-local skill that shadows a built-in of the same name" do
      stub_local_skill("investigate", description: "Repo override.")

      sign_in_as(user)
      get "/api/v1/app/repositories/#{repository.id}/skills"

      expect(response).to have_http_status(:ok)
      investigate = parse_body.fetch("skills").select { |skill| skill["name"] == "investigate" }.sole
      expect(investigate["source"]).to eq("repo_override")
      expect(investigate["shadows_built_in"]).to eq(true)
      expect(investigate["resolved_path"]).to eq(".syrus/skills/investigate/SKILL.md")
      expect(investigate["description"]).to eq("Repo override.")
    end

    it "lists an unshadowed repo-local skill alongside the built-in" do
      stub_local_skill("audit")

      sign_in_as(user)
      get "/api/v1/app/repositories/#{repository.id}/skills"

      expect(response).to have_http_status(:ok)
      names_and_sources = parse_body["skills"].map { |s| [ s["name"], s["source"], s["shadows_built_in"] ] }
      expect(names_and_sources).to include(
        [ "audit", "repo_override", false ],
        [ "investigate", "built_in", false ]
      )
    end

    it "404s for a repository the signed-in user doesn't own" do
      stub_repo_local_tree([])
      other_repository = Factories.repository(user: Factories.user, owner: "other", name: "private")
      sign_in_as(user)

      get "/api/v1/app/repositories/#{other_repository.id}/skills"

      expect(response).to have_http_status(:not_found)
    end

    it "lists skills for a read-tier collaborator" do
      repository
      collaborator = Factories.user(email_address: "skill-reader@example.com", admin: false)
      repository.repository_memberships.create!(user: collaborator, role: "read")
      # A lookup as the owner would return the previously cached built-ins.
      stub_repo_local_tree([])
      expect(Skills.all_for(repository:, user:).map(&:source)).to all(eq(:built_in))
      stub_local_skill("audit")
      sign_in_as(collaborator)

      get "/api/v1/app/repositories/#{repository.id}/skills"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("skills")).to include(
        include("name" => "investigate", "source" => "built_in"),
        include("name" => "audit", "source" => "repo_override")
      )
    end

    it "returns an ETag-backed command projection for the chat composer" do
      stub_local_skill("investigate", parameters: [ { "key" => "question", "type" => "string", "required" => true, "label" => "Question" } ])
      sign_in_as(user)

      get "/api/v1/app/repositories/#{repository.id}/skills", params: { fields: "commands" }

      expect(response).to have_http_status(:ok)
      etag = response.headers.fetch("ETag")
      expect(parse_body.fetch("v")).to eq(1)
      command = parse_body.fetch("skills").select { |skill| skill["name"] == "investigate" }.sole
      expect(command).to eq(
        "name" => "investigate", "description" => "Does a thing.", "parameters" => [ { "key" => "question", "required" => true } ]
      )

      get "/api/v1/app/repositories/#{repository.id}/skills", params: { fields: "commands" }, headers: { "If-None-Match" => etag }

      expect(response).to have_http_status(:not_modified)
    end
  end

  describe "POST create" do
    around do |example|
      old_runner = RunJob.agent_runner
      RunJob.agent_runner = nil
      example.run
    ensure
      RunJob.agent_runner = old_runner
    end

    it "401s with a JSON error when signed out" do
      post "/api/v1/app/repositories/#{repository.id}/skills", params: { name: "investigate", args: { question: "x" } }

      expect(response).to have_http_status(:unauthorized)
    end

    it "creates a skill-kind Job and redirects to the job page" do
      stub_repo_local_tree([])
      sign_in_as(user)

      expect {
        post "/api/v1/app/repositories/#{repository.id}/skills",
             params: { name: "investigate", args: { question: "What does the widget do?" } },
             as: :json
      }.to change(Job, :count).by(1)

      expect(response).to have_http_status(:created)
      job = Job.last
      expect(job.kind).to eq("direct")
      expect(job.skill_name).to eq("investigate")
      expect(job.skill_args).to eq({ "question" => "What does the widget do?" })
      expect(parse_body.dig("job", "skill_name")).to eq("investigate")
      expect(parse_body["redirect_to"]).to eq("/jobs/#{job.id}")
    end

    it "returns a validation error without creating a Job when required args are missing" do
      stub_repo_local_tree([])
      sign_in_as(user)

      expect {
        post "/api/v1/app/repositories/#{repository.id}/skills",
             params: { name: "investigate", args: {} },
             as: :json
      }.not_to change(Job, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
      expect(parse_body.dig("error", "message")).to include("question")
    end

    it "returns a validation error when the skill name doesn't resolve" do
      stub_repo_local_tree([])
      sign_in_as(user)

      expect {
        post "/api/v1/app/repositories/#{repository.id}/skills",
             params: { name: "does-not-exist", args: {} },
             as: :json
      }.not_to change(Job, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
      expect(parse_body.dig("error", "message")).to include("does-not-exist")
    end

    it "sets delivery_track when provided" do
      stub_repo_local_tree([])
      sign_in_as(user)

      post "/api/v1/app/repositories/#{repository.id}/skills",
           params: { name: "investigate", args: { question: "What does the widget do?" }, delivery_track: "hotfix" },
           as: :json

      expect(response).to have_http_status(:created)
      expect(Job.last.delivery_track).to eq("hotfix")
    end

    it "allows write-tier collaborators to launch skills" do
      stub_repo_local_tree([])
      repository
      collaborator = Factories.user(email_address: "skill-writer@example.com", admin: false)
      repository.repository_memberships.create!(user: collaborator, role: "write")
      sign_in_as(collaborator)

      expect {
        post "/api/v1/app/repositories/#{repository.id}/skills",
             params: { name: "investigate", args: { question: "What changed?" } },
             as: :json
      }.to change(Job, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(Job.last).to have_attributes(repository_id: repository.id, user_id: collaborator.id)
    end

    it "forbids read-tier collaborators from launching skills" do
      stub_repo_local_tree([])
      repository
      collaborator = Factories.user(email_address: "skill-read-only@example.com", admin: false)
      repository.repository_memberships.create!(user: collaborator, role: "read")
      sign_in_as(collaborator)

      expect {
        post "/api/v1/app/repositories/#{repository.id}/skills",
             params: { name: "investigate", args: { question: "What changed?" } },
             as: :json
      }.not_to change(Job, :count)

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
    end

    it "rejects an agent provider the user hasn't configured" do
      stub_repo_local_tree([])
      user.update!(locale: "la")
      sign_in_as(user)

      expect {
        post "/api/v1/app/repositories/#{repository.id}/skills",
             params: { name: "investigate", args: { question: "x" }, agent_provider: "codex" },
             as: :json
      }.not_to change(Job, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.skills.agent_not_configured", locale: :la))
    end
  end
end
