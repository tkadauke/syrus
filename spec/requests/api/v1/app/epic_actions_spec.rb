require "rails_helper"
require "support/request_git_remote"
require "support/unlanding_feature"

RSpec.describe "Epic actions", type: :request do
  include RequestGitRemote

  let(:user) { Factories.user(admin: true) }
  let(:repo) { Factories.repository(user:) }
  let(:epic) { Factories.epic(repository: repo) }

  before { sign_in_as(user) }

  def read(operation = "discover", **options)
    post "/api/v1/app/actions/#{operation}", params: {
      account: user.id, route: "/", provider: "core.epics", selection: [], **options
    }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("rows")
  end

  def target(record = epic)
    read("lookup", command: "identifier", query: record.slug).sole.except("label")
  end

  def invoke(command, targets: [ target ], endpoint: "execute", **fields)
    post "/api/v1/app/epics/actions/#{endpoint}", params: { account: user.id, command:, targets:, **fields }, as: :json
  end

  it "uses display numbers and rejects stale targets without substituting another Epic" do
    chosen = target
    invoke("link", targets: [ chosen ], endpoint: "preview")
    expect(response.parsed_body).to include("slug" => epic.slug, "path" => "/epics/#{epic.id}")
    epic.update!(title: "Edited")
    invoke("claim", targets: [ chosen ])
    expect(response).to have_http_status(:conflict)
    expect(epic.reload).not_to be_claimed
    expect(read(current: chosen).pluck("key")).not_to include("claim")
  end

  it "claims, releases, reassigns and archives through the owner workflow" do
    invoke("claim")
    expect(epic.reload.owner_user).to eq(user)
    expect(read(current: target)).to include(include("key" => "claim", "disabled" => be_present))
    invoke("unclaim")
    expect(epic.reload).not_to be_claimed
    owner = Factories.user(admin: true)
    invoke("reassign", value: owner.email_address)
    expect(epic.reload.owner_user).to eq(owner)
    invoke("archive")
    expect(epic.reload).to be_archived
  end

  it "rejects cycles, derived edge removal and replay" do
    other = Factories.epic(repository: repo)
    invoke("add_dependency", value: epic.slug)
    expect(response).to have_http_status(:unprocessable_content)
    chosen = target
    invoke("add_dependency", targets: [ chosen ], value: other.slug)
    edge = epic.dependencies.find_by!(depends_on_epic: other)
    invoke("remove_dependency", targets: [ chosen ], value: edge.id)
    expect(response).to have_http_status(:conflict)
    invoke("remove_dependency", value: edge.id)
    expect(epic.dependencies.reload).to be_empty
    derived = epic.dependencies.create!(derived: true, depends_on_epic: other)
    invoke("remove_dependency", value: derived.id)
    expect(derived.reload).to be_persisted
  end

  it "restricts administration and hides writes from readers" do
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    chosen = target
    sign_in_as(reader)
    post "/api/v1/app/actions/discover", params: { account: reader.id, route: "/", provider: "core.epics", selection: [], current: chosen }, as: :json
    keys = response.parsed_body.fetch("rows").pluck("key")
    expect(keys).to include("history", "link")
    expect(keys & %w[claim reassign restack approval]).to be_empty
    invoke("approval", account: reader.id, value: "if_graders_pass", targets: [ chosen ])
    expect(response).to have_http_status(:conflict)
  end

  it "guards state, backlog and approval changes" do
    invoke("approval", value: "if_graders_pass")
    expect(epic.reload.auto_approve_mode).to eq("if_graders_pass")
    invoke("state", value: "done", override: true)
    expect(response).to have_http_status(:conflict)
    epic.update!(state: "ready")
    invoke("backlog")
    expect(epic.reload).to be_backlog
    invoke("state", value: "archived")
    expect(epic.reload).to be_archived
  end

  it "rejects the whole selection after a change and starts a fresh selection" do
    other = Factories.epic(repository: repo)
    [ epic, other ].each_with_index do |item, index|
      Factories.job_record(repository: repo, epic: item, issue_number: index + 1, state: "blocked_by_epic")
      item.reload.update!(state: "ready")
    end
    selection = [ target(other), target ]
    expect(read(selection:)).to include(include("key" => "bulk_start", "disabled" => nil))
    epic.update!(title: "Different")
    invoke("bulk_start", targets: selection)
    expect(response).to have_http_status(:conflict)
    expect(other.reload).to be_ready
    invoke("bulk_start", targets: [ target(other), target ])
    expect(response).to have_http_status(:ok)
    expect([ epic.reload, other.reload ]).to all(be_in_progress)
  end

  it "restacks only the reviewed topology and records an operator audit" do
    epic.update!(state: "in_progress")
    root = Factories.job_with_run(
      user:, repository: repo, epic:, issue_number: 41, state: "approved", branch_name: "syrus/root", pr_number: 41,
      commits_behind_base: 0, mergeability_base_ref: repo.default_branch,
      workflow_attrs: { state: "succeeded" }, step_attrs: { state: "succeeded" },
      run_attrs: { state: "succeeded", head_sha: "a" * 40 }
    )
    child = Factories.job_record(repository: repo, epic:, issue_number: 42, state: "approved",
      branch_name: "syrus/child", pr_number: 42, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    JobDependency.create!(job: child, depends_on_job: root, source: "manual")
    invoke("restack", endpoint: "preview")
    plan = response.parsed_body
    expect(plan.dig("plan", "branch_order").pluck("job_id")).to eq([ root.id, child.id ])
    invoke("restack", review: "different", value: "Repair parent")
    expect(response).to have_http_status(:conflict)
    expect(child.reload.parent_job).to be_nil
    invoke("restack", review: plan.fetch("review"), value: "Repair parent")
    expect(response).to have_http_status(:ok)
    expect(child.reload.parent_job).to eq(root)
    expect(child.workflows.where(trigger_kind: "stack_rebase")).to exist
    expect(AdminAction.where(action: "repair_restack_epic", user:)).to exist
  end

  it "keeps reversal unavailable while the feature is off" do
    disable_unlanding!
    expect(read.pluck("key") & %w[plan unland]).to be_empty
    invoke("plan", endpoint: "preview")
    expect(response).to have_http_status(:conflict)
  end

  it "preflights the landed change and only rolls back the exact reviewed plan" do
    enable_unlanding!
    epic.update!(state: "in_progress")
    child = Factories.job_record(repository: repo, epic:, state: "closed", closure_reason: "pr_merged")
    epic.auto_complete! unless epic.reload.done?
    with_landed_commit(child) do |sha|
      chosen = target
      invoke("plan", endpoint: "preview", targets: [ chosen ])
      expect(response.parsed_body.dig("plan", "commits")).to eq([ sha ])
      invoke("unland", endpoint: "preview", targets: [ chosen ])
      review = response.parsed_body.fetch("review")
      invoke("unland", targets: [ chosen ], review: "obsolete")
      expect(response).to have_http_status(:conflict)
      expect(epic.rollback_jobs).to be_empty
      invoke("unland", targets: [ chosen ], review:)
      expect(response).to have_http_status(:ok), response.body
      expect(epic.rollback_jobs.reload.sole.workflows.last.artifact("unland_commit_shas")).to eq([ sha ])
    end
  end

  it "rejects invalid selections and unready starts, then starts the selected ready Epic" do
    invoke("start")
    expect(response).to have_http_status(:conflict)
    Factories.job_record(repository: repo, epic:, state: "blocked_by_epic")
    epic.reload.update!(state: "ready")
    chosen = target
    invoke("bulk_start", targets: [ chosen, "invalid" ])
    expect(response).to have_http_status(:conflict)
    expect(epic.reload).to be_ready
    invoke("start", targets: [ chosen ])
    expect(epic.reload).to be_in_progress
  end

  it "offers only eligible choices and rechecks ownership when executing" do
    other = Factories.user(admin: true)
    epic.claim!(other)
    expect(read("lookup", command: "claim", query: epic.slug)).to be_empty
    expect(read("lookup", command: "link", query: epic.title)).to include(include("id" => epic.id.to_s))
    invoke("claim")
    expect(response).to have_http_status(:conflict)
    expect(epic.reload.owner_user).to eq(other)
  end

  it "checks the repository and account before handing off to the Epic and Job forms" do
    chosen = target
    invoke("new", targets: [], endpoint: "preview")
    expect(response).to have_http_status(:ok)
    %w[edit job].each do |key|
      invoke(key, targets: [ chosen ], endpoint: "preview")
      expect(response.parsed_body).to include("repository_id" => repo.id, "slug" => epic.slug)
    end
    invoke("job", account: -1, targets: [ chosen ], endpoint: "preview")
    expect(response).to have_http_status(:conflict)
    epic.archive!
    invoke("edit", targets: [ chosen ], endpoint: "preview")
    expect(response).to have_http_status(:conflict)
  end

  it "withholds administrative actions and advancement for a product owner with repository write access" do
    writer = Factories.user(admin: false, role: "product_owner")
    RepositoryMembership.create!(repository: repo, user: writer, role: "write")
    chosen = target
    sign_in_as(writer)
    keys = read(current: chosen, account: writer.id).pluck("key")
    expect(keys).to include("edit", "state")
    expect(keys & %w[reassign restack start]).to be_empty
    invoke("reassign", account: writer.id, targets: [ chosen ], value: writer.email_address)
    expect(response).to have_http_status(:conflict)
    expect(epic.reload).not_to be_claimed
  end
end
