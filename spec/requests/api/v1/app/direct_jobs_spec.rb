require "rails_helper"

RSpec.describe "API: /api/v1/app/direct_jobs", :full_chat_access, type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  around do |example|
    old_runner = RunJob.agent_runner
    RunJob.agent_runner = nil
    example.run
  ensure
    RunJob.agent_runner = old_runner
  end

  def parse_body
    JSON.parse(response.body)
  end

  def upload_file(name: "notes.md", content_type: "text/markdown", content: "# Notes")
    file = Tempfile.new([ "direct-job", File.extname(name) ])
    file.binmode
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, content_type, original_filename: name)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/jobs/new"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "accepts a bearer API token for app API requests" do
    token = user.generate_api_token!
    repository

    get "/api/v1/app/jobs/new", headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["repositories"]).to include(include("slug" => "acme/widgets"))
  end

  it "creates direct jobs with a bearer API token" do
    token = user.generate_api_token!

    expect {
      post "/api/v1/app/jobs",
           params: {
             repository_id: repository.id,
             title: "Summon the build consul",
             prompt: "Make the tiny CLI action work.",
             priority: "medium"
           },
           headers: { "Authorization" => "Bearer #{token}" }
    }.to change(Job, :count).by(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:created)
    expect(parse_body.dig("job", "title")).to eq("Summon the build consul")
  end

  it "creates direct jobs with a repository slug" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository: repository.slug,
      title: "Summon the slug consul",
      prompt: "Make the tiny CLI action work.",
      priority: "medium"
    }

    expect(response).to have_http_status(:created)
    expect(Job.order(:id).last).to have_attributes(
      title: "Summon the slug consul",
      repository_id: repository.id
    )
  end

  it "stores a question-eagerness override from the filing form" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Ask before choosing",
      prompt: "Implement the requested behavior.",
      question_eagerness: "collaborative"
    }

    expect(response).to have_http_status(:created)
    expect(Job.order(:id).last).to have_attributes(question_eagerness: "collaborative")
  end

  it "rejects an invalid question-eagerness override with localized copy" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Ask unpredictably",
        prompt: "Implement the requested behavior.",
        question_eagerness: "sometimes"
      }
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.direct_jobs.invalid_question_eagerness"))
  end

  it "accepts an explicit planned execution override for direct Jobs" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Fix Xcode project",
      prompt: "The mobile app needs an Xcode project repair.",
      planned_execution: {
        project_label: "iOS App",
        target_label: "//ios:app",
        capabilities: { os: [ "macos" ] }
      }
    }

    expect(response).to have_http_status(:created)
    expect(Job.order(:created_at).last.planned_execution_json).to include(
      "project_label" => "iOS App",
      "target_label" => "//ios:app",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "operator"
    )
  end

  it "rejects malformed explicit planned execution capabilities" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Fix Xcode project",
        prompt: "The mobile app needs an Xcode project repair.",
        planned_execution: {
          capabilities: "macos"
        }
      }
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "rejects non-OS planned execution capabilities before persisting a Job" do
    sign_in_as(user)
    before = Job.count

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Install ordinary dependencies",
      prompt: "Use repository preparation for Ruby and Node.",
      planned_execution: { capabilities: { os: [ "linux" ], runtime: [ "node", "ruby" ] } }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(Job.count).to eq(before)
  end

  # This used to be rejected as "mutually incompatible", because placement was
  # inferred by matching the prompt against platform keyword lists and this
  # prompt matched two of them. Nothing reads the prompt now, so there is no
  # conflict to detect and no reason to refuse the Job: it is created and runs
  # on the Linux default until someone declares otherwise.
  it "creates a direct Job on the default host however many platforms its prompt names" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Fix iOS and Windows installers",
      prompt: "Update the Xcode project and the Windows MSBuild installer."
    }

    expect(response).to have_http_status(:created)
    job = Job.order(:id).last
    expect(job.planned_execution_capabilities).to eq("os" => [ "linux" ])
    expect(job.planned_execution_source).to eq("defaulted")
  end

  it "returns the direct job form options for the signed-in user" do
    sign_in_as(user)
    user.update!(agent_provider: "codex", claude_oauth_token: "oat-test", codex_auth_mode: "api_key", codex_api_key: "sk-test")
    archived = Factories.repository(user: user, owner: "acme", name: "archive")
    archived.archive!
    Factories.repository(user: Factories.user, owner: "other", name: "private")

    get "/api/v1/app/jobs/new", params: { repository_id: repository.id, create_more: "1" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["repositories"]).to contain_exactly(
      include(
        "id" => repository.id,
        "slug" => "acme/widgets",
        "default_agent_provider" => "codex",
        "default_agent_provider_label" => "Codex"
      )
    )
    expect(body["configured_agent_providers"]).to contain_exactly(
      include("value" => "claude", "label" => "Claude Code", "models" => include(include("id" => "claude-sonnet-4-6"))),
      include("value" => "codex", "label" => "Codex", "models" => include(include("id" => "gpt-5.2-codex")))
    )
    expect(body.dig("provider_routing_options", "effort_levels").map { |option| option["value"] }).to include("high")
    expect(body["selected_repository_id"]).to eq(repository.id.to_s)
    expect(body["create_more"]).to eq(true)
    expect(body["prompt_templates"]).to include(include("id" => "configure-syrus-prep", "name" => "Configure Syrus build dependencies"))
    expect(body["prompt_templates"].flat_map(&:keys)).not_to include("prompt")
    expect(body["priorities"].map { |priority| priority["value"] }).to eq(Job::PRIORITIES)
    expect(body["accepted_file_content_types"]).to include("application/pdf")
  end

  it "loads a prompt template body separately with private caching" do
    sign_in_as(user)

    get "/api/v1/app/jobs/new/prompt_templates/configure-syrus-prep"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("id" => "configure-syrus-prep", "prompt" => include("syrus"))
    expect(response.headers["ETag"]).to be_present
    expect(response.headers["Cache-Control"]).to include("private")
  end

  it "includes writable shared repositories in the direct job form" do
    repository
    collaborator = Factories.user(email_address: "direct-writer@example.com", admin: false)
    repository.repository_memberships.create!(user: collaborator, role: "write")
    read_only = Factories.repository(user: user, owner: "acme", name: "read-only-direct")
    read_only.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    get "/api/v1/app/jobs/new", params: { repository_id: repository.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["repositories"]).to contain_exactly(include("id" => repository.id, "slug" => "acme/widgets"))
    expect(body["selected_repository_id"]).to eq(repository.id.to_s)
  end

  it "allows write-tier collaborators to create direct jobs by repository id and slug" do
    repository
    collaborator = Factories.user(email_address: "direct-job-writer@example.com", admin: false)
    repository.repository_memberships.create!(user: collaborator, role: "write")
    sign_in_as(collaborator)

    job_count = Job.count
    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Shared repo job",
      prompt: "Work on the shared repository."
    }
    expect(response).to have_http_status(:created), response.body
    expect(Job.count).to eq(job_count + 1)
    expect(Job.order(:id).last).to have_attributes(repository_id: repository.id, user_id: collaborator.id)

    job_count = Job.count
    post "/api/v1/app/jobs", params: {
      repository: repository.slug,
      title: "Shared slug job",
      prompt: "Work on the shared repository by slug."
    }
    expect(response).to have_http_status(:created), response.body
    expect(Job.count).to eq(job_count + 1)
    expect(Job.order(:id).last).to have_attributes(repository_id: repository.id, user_id: collaborator.id)
  end

  it "allows team-granted write collaborators to create direct jobs" do
    repository
    collaborator = Factories.user(email_address: "direct-job-team-writer@example.com", admin: false)
    team = Team.create!(name: "Direct Job Writers")
    team.team_memberships.create!(user: collaborator, role: "member")
    team.team_repositories.create!(repository: repository, role: "write")
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Team shared repo job",
        prompt: "Work on the team-granted repository."
      }
    }.to change(Job, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(Job.order(:id).last).to have_attributes(repository_id: repository.id, user_id: collaborator.id)
  end

  it "forbids read-tier collaborators from creating direct jobs" do
    repository
    collaborator = Factories.user(email_address: "direct-job-reader@example.com", admin: false)
    repository.repository_memberships.create!(user: collaborator, role: "read")
    sign_in_as(collaborator)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Read-only job",
        prompt: "This should not be filed."
      }
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "includes the target epic in the new-job form payload when epic_id is provided" do
    sign_in_as(user)
    epic = Factories.epic(repository: repository, user: user)

    get "/api/v1/app/jobs/new", params: { repository_id: repository.id, epic_id: epic.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["selected_epic_id"]).to eq(epic.id.to_s)
    expect(body["epic"]).to include("id" => epic.id, "display_number" => epic.slug, "title" => epic.title)
  end

  it "omits the epic from the new-job form payload when epic_id belongs to a different repository" do
    sign_in_as(user)
    other_repo = Factories.repository(user: user)
    foreign_epic = Factories.epic(repository: other_repo, user: user)

    get "/api/v1/app/jobs/new", params: { repository_id: repository.id, epic_id: foreign_epic.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["selected_epic_id"]).to be_nil
    expect(body["epic"]).to be_nil
  end

  it "creates a direct job, starts the workflow, and returns its redirect" do
    sign_in_as(user)
    RunJob.agent_runner = ->(**_) { raise "explicit direct job titles should not invoke the title agent" }

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Bump Ruby version",
        prompt: "Update the Ruby version in .ruby-version to 3.3.0.",
        priority: "high"
      }
    }.to change(Job, :count).by(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.kind).to eq("direct")
    expect(new_job.issue_title).to eq("Bump Ruby version")
    expect(new_job).not_to be_title_pending
    expect(new_job.issue_body).to eq("Update the Ruby version in .ruby-version to 3.3.0.")
    expect(new_job.priority).to eq("high")
    expect(new_job.issue_number).to be_nil
    expect(new_job.repository).to eq(repository)
    expect(new_job.runs.count).to eq(1)
    expect(ActiveJob::Base.queue_adapter.enqueued_jobs.map { |entry| entry[:job] }).not_to include(GenerateJobTitleJob)
    expect(new_job.runs.first.trigger_kind).to eq("initial")
    expect(new_job.runs.first.prompt).to include("Update the Ruby version")
    expect(parse_body).to include(
      "message" => I18n.t("api.direct_jobs.created"),
      "create_more" => false,
      "redirect_to" => job_path(new_job)
    )
    expect(parse_body.dig("job", "title")).to eq("Bump Ruby version")
    expect(parse_body.dig("job", "title_pending")).to eq(false)
  end

  it "reuses the hidden direct-job proposal session across direct jobs for the same user" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "First direct job",
        prompt: "Create the first direct job."
      }
      expect(response).to have_http_status(:created)

      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Second direct job",
        prompt: "Create the second direct job."
      }
      expect(response).to have_http_status(:created)
    }.to change(Job, :count).by(2)
      .and change { ChatSession.where(user: user, system_kind: "direct_job_api").count }.by(1)

    expect(ChatSession.where(user: user, system_kind: "direct_job_api").count).to eq(1)
  end

  it "sets target_branch when provided so the PR opens against an explicit base" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Backport hotfix",
      prompt: "Backport the fix to the release branch.",
      target_branch: "release/4.2"
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.target_branch).to eq("release/4.2")
    expect(new_job.effective_base_branch).to eq("release/4.2")
  end

  it "leaves target_branch nil when not provided" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Ordinary job",
      prompt: "Do the normal thing."
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.target_branch).to be_nil
  end

  it "sets delivery_track when provided" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Ship a hotfix",
      prompt: "Land this straight on the hotfix track.",
      delivery_track: "hotfix"
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.delivery_track).to eq("hotfix")
  end

  it "leaves delivery_track nil when not provided" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      title: "Ordinary job",
      prompt: "Do the normal thing."
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.delivery_track).to be_nil
  end

  it "holds product-owner direct jobs before triage release" do
    user.update!(role: "product_owner")
    sign_in_as(user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: "Draft onboarding copy",
        prompt: "Turn the onboarding notes into implementation-ready work."
      }
    }.to change(Job, :count).by(1)
    expect(RunJob).not_to have_been_enqueued

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job).to be_needs_triage
    expect(new_job.runs).to be_empty
    expect(parse_body.dig("job", "state")).to eq("needs_triage")
  end

  it "marks the title pending and enqueues title generation when the title is blank" do
    sign_in_as(user)
    RunJob.agent_runner = ->(**_) { raise "blank direct job titles should not invoke the title agent inline" }

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        title: " ",
        prompt: "- `Tighten the dashboard filters`\n\nUse native validity for the form."
      }
    }.to have_enqueued_job(GenerateJobTitleJob)

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.issue_title).to eq("Generating title...")
    expect(new_job).to be_title_pending
    expect(parse_body.dig("job", "title")).to eq("Generating title...")
    expect(parse_body.dig("job", "title_pending")).to eq(true)
  end

  it "uses an explicitly selected configured agent/model/effort for the job, workflow, and run" do
    sign_in_as(user)
    user.update!(claude_oauth_token: "oat-test", codex_auth_mode: "api_key", codex_api_key: "sk-test")

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      agent_provider: "codex",
      model: "gpt-5.2-codex",
      effort_level: "high",
      prompt: "Do something."
    }

    new_job = Job.order(:created_at).last
    expect(new_job.agent_provider).to eq("codex")
    expect(new_job.model).to eq("gpt-5.2-codex")
    expect(new_job.effort_level).to eq("high")
    expect(new_job.workflows.order(:created_at).last.agent_provider).to eq("codex")
    expect(new_job.workflows.order(:created_at).last.model).to eq("gpt-5.2-codex")
    expect(new_job.workflows.order(:created_at).last.effort_level).to eq("high")
    expect(new_job.runs.first.agent_provider).to eq("codex")
    expect(new_job.runs.first.model).to eq("gpt-5.2-codex")
    expect(new_job.runs.first.effort_level).to eq("high")
  end

  it "defaults direct jobs to the owner's default agent" do
    sign_in_as(user)
    user.update!(agent_provider: "codex", claude_oauth_token: "oat-test",
                 codex_auth_mode: "api_key", codex_api_key: "sk-test")

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      prompt: "Do something."
    }

    new_job = Job.order(:created_at).last
    expect(new_job.agent_provider).to eq("codex")
    expect(new_job.workflows.order(:created_at).last.agent_provider).to eq("codex")
    expect(new_job.runs.first.agent_provider).to eq("codex")
  end

  it "keeps the operator on the new form when Create More is checked" do
    sign_in_as(user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      prompt: "Do something.",
      create_more: "1"
    }

    expect(response).to have_http_status(:created)
    expect(parse_body).to include(
      "create_more" => true,
      "redirect_to" => new_job_path(repository_id: repository.id, create_more: "1")
    )
  end

  it "creates file attachments for the new job" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        prompt: "Read the context and update the app.",
        job_attachment: {
          files: [ upload_file ]
        }
      }
    }.to change(Document, :count).by(1)

    new_job = Job.order(:created_at).last
    attachments = new_job.job_attachments.includes(file_attachment: :blob)
    expect(attachments.map(&:kind)).to contain_exactly("file")
    expect(attachments.detect(&:file?)&.filename).to eq("notes.md")
  end

  it "keeps Depends-on text in the direct prompt without parsing dependencies" do
    sign_in_as(user)
    Factories.job_record(user: user, repository: repository, issue_number: 41)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        prompt: "Do something useful.\nDepends-on: #41"
      }
    }.to change(Job, :count).by(1)

    new_job = Job.order(:created_at).last
    expect(response).to have_http_status(:created)
    expect(new_job.issue_body).to include("Depends-on: #41")
    expect(new_job.dependencies).to be_empty
  end

  it "rejects invalid attachments and destroys the draft job" do
    sign_in_as(user)

    expect(ActiveStorage::Blob.service).not_to receive(:upload)
    before_counts = {
      blobs: ActiveStorage::Blob.count,
      jobs: Job.count,
      proposals: ChatProposal.count,
      chats: ChatSession.where(user: user, system_kind: "direct_job_api").count,
      messages: ChatMessage.count
    }

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      prompt: "Use this file.",
      job_attachment: {
        files: [ upload_file(name: "archive.zip", content_type: "application/zip", content: "zip") ]
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
    expect(ActiveStorage::Blob.count).to eq(before_counts.fetch(:blobs))
    expect(Job.count).to eq(before_counts.fetch(:jobs))
    expect(ChatProposal.count).to eq(before_counts.fetch(:proposals))
    expect(ChatSession.where(user: user, system_kind: "direct_job_api").count).to eq(before_counts.fetch(:chats))
    expect(ChatMessage.count).to eq(before_counts.fetch(:messages))
  end

  it "rejects blank prompts, missing repositories, and unconfigured agents" do
    sign_in_as(user)
    user.update!(claude_oauth_token: "oat-test")

    errors = []
    aggregate_failures do
      expect {
        post "/api/v1/app/jobs", params: { repository_id: repository.id, prompt: "  " }
      }.not_to change(Job, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
      errors << parse_body.dig("error", "message")

      expect {
        post "/api/v1/app/jobs", params: { repository_id: "", prompt: "Do something." }
      }.not_to change(Job, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
      errors << parse_body.dig("error", "message")

      expect {
        post "/api/v1/app/jobs", params: { repository_id: repository.id, agent_provider: "codex", prompt: "Do something." }
      }.not_to change(Job, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
      errors << parse_body.dig("error", "message")
    end
    expect(errors).to eq(errors.uniq), "Each invalid input should identify a distinct problem"
  end

  it "does not create a direct job for another user's repository" do
    sign_in_as(user)
    foreign_repo = Factories.repository(user: Factories.user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: foreign_repo.id,
        prompt: "Do something."
      }
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "attaches the job to an epic in the same repository when epic_id is provided" do
    sign_in_as(user)
    epic = Factories.epic(repository: repository, user: user)

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      epic_id: epic.id,
      prompt: "Add a piece of the Epic."
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.epic).to eq(epic)
  end

  it "chains a job added to a non-empty epic onto its tail through the proposal path" do
    sign_in_as(user)
    epic = Factories.epic(repository: repository, user: user)
    existing = Factories.job_record(user: user, repository: repository, epic: epic, issue_title: "Existing child")

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        epic_id: epic.id,
        title: "Next child",
        prompt: "Add the next stacked child."
      }
    }.to change(Job, :count).by(1)

    expect(response).to have_http_status(:created)
    created = Job.order(:id).last
    expect(created.epic).to eq(epic)
    expect(created.dependencies.map(&:depends_on_job)).to eq([ existing ])
  end

  it "creates a linear dependency when depends_on_job_ids names the epic tail" do
    sign_in_as(user)
    epic = Factories.epic(repository: repository, user: user)
    first = Factories.job_record(user: user, repository: repository, epic: epic, issue_title: "Existing child")

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      epic_id: epic.id,
      title: "Next child",
      prompt: "Add the next stacked child.",
      depends_on_job_ids: [ first.id ]
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.epic).to eq(epic)
    expect(new_job.dependencies.map(&:depends_on_job)).to eq([ first ])
    expect(epic.jobs.reload).to contain_exactly(first, new_job)
  end

  it "rejects an epic_id that does not belong to the target repository" do
    sign_in_as(user)
    other_repo = Factories.repository(user: user)
    foreign_epic = Factories.epic(repository: other_repo, user: user)

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        epic_id: foreign_epic.id,
        prompt: "Do something."
      }
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "assigns owner_user_id to a fellow repository member" do
    sign_in_as(user)
    teammate = Factories.user
    RepositoryMembership.create!(repository: repository, user: teammate, role: "write")

    post "/api/v1/app/jobs", params: {
      repository_id: repository.id,
      owner_user_id: teammate.id,
      prompt: "Do something on the teammate's behalf."
    }

    expect(response).to have_http_status(:created)
    new_job = Job.order(:created_at).last
    expect(new_job.owner_user).to eq(teammate)
  end

  it "rejects an owner_user_id for a user without repository access" do
    sign_in_as(user)
    outsider = Factories.user

    expect {
      post "/api/v1/app/jobs", params: {
        repository_id: repository.id,
        owner_user_id: outsider.id,
        prompt: "Do something."
      }
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end
end
