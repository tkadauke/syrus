require "rails_helper"
require "support/request_git_remote"
require "support/unlanding_feature"

RSpec.describe "Job collaboration actions", type: :request do
  include RequestGitRemote
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repository) { Factories.repository(user:) }
  let!(:job) { Factories.job_record(repository:, issue_title: "Target") }
  let(:target) { { type: "job", id: job.id.to_s, revision: job.entity_revision.to_s } }
  let(:context) { { account: user.id, provider: "core.jobCollaboration", route: "/jobs", selection: [] } }
  let(:path) { "/api/v1/app/jobs/#{job.id}" }

  before { sign_in_as(user) }

  def discover(current = target)
    post "/api/v1/app/actions/discover", params: context.merge(current:), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows").pluck("key")
  end

  def plan(command, value, remove: nil)
    post "#{path}/collaboration/planning", params: context.merge(command:, target:, value: value.to_s, remove: remove&.to_s), as: :json
  end

  def guard(key)
    { action_account: user.id.to_s, job_action: key, action_job: target[:id], action_revision: target[:revision] }
  end

  it "discovers current commands from policy and state and withdraws a stale target" do
    expect(discover).to include("priority", "pin", "identifier", "link", "discussion", "assignEpic")
    expect(discover).not_to include("owner", "release", "answer", "failure", "feedback", "removeTag", "unland")
    job.update!(priority: "low")
    expect(discover).to be_empty
    patch "#{path}/priority", params: guard("priority").merge(priority: "high"), as: :json
    expect(response).to have_http_status(:conflict)
    expect(job.reload.priority).to eq("low")
  end

  it "limits explicit targets to visible eligible Jobs" do
    other = Factories.job_record(issue_title: "Target")
    expect(discover(nil)).to include("priority")
    post "/api/v1/app/actions/lookup", params: context.merge(command: "priority", query: "Target"), as: :json
    expect(response.parsed_body.fetch("rows")).to contain_exactly(include("id" => job.id.to_s))
    expect(discover(target.merge(id: other.id.to_s))).to be_empty
  end

  def lookup(command)
    post "/api/v1/app/actions/lookup", params: context.merge(command:, query: ""), as: :json
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows").pluck("id")
  end

  it "offers no explicit commands when the account cannot see any Jobs" do
    outsider = Factories.user(admin: false)
    sign_in_as(outsider)
    post "/api/v1/app/actions/discover", params: context.merge(account: outsider.id), as: :json
    expect(response.parsed_body).to include("failed" => false, "rows" => [])
  end

  it "hides explicit commands without an eligible target and looks beyond newer ineligible Jobs" do
    expect(discover(nil)).not_to include("answer", "move", "unpin", "detach", "feedback", "removeDependency")
    Actions::Catalog::MAX.times do |index|
      Factories.job_record(repository:, issue_number: 100 + index, investigation: true)
    end
    expect(lookup("assignEpic")).to eq([ job.id.to_s ])
    job.update!(investigation: true)
    expect(discover(nil)).not_to include("assignEpic")
  end

  def reads
    count = 0
    subscriber = ->(*args) { count += 1 if args.last[:sql].match?(/\bSELECT\b/i) && !args.last[:cached] }
    ActiveRecord::Base.uncached { ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield } }
    count
  end

  it "batches visibility, pin and owner membership reads as pickers grow" do
    owner = Actions::Providers::JobCollaboration.new(admin)
    choices = -> { Actions::JobOptions.new(admin, job, owner).for("owner", "").fetch(:choices) }
    pickers = -> { [ lookup("priority"), lookup("pin"), choices.call ] }
    pickers.call
    baseline = reads { pickers.call }
    6.times do |index|
      Factories.job_record(repository:, issue_number: 200 + index)
      RepositoryMembership.create!(repository:, user: Factories.user, role: "read")
    end
    # Allow incidental request bookkeeping, but not a read per additional row.
    expect(reads { pickers.call }).to be <= baseline + 3
    expect(lookup("pin")).to match_array(repository.jobs.ids.map(&:to_s))
  end

  it "preserves an Epic prerequisite when assignment would make the Job wait on itself" do
    epic = Factories.epic(repository:)
    plan("addEpicDependency", epic.id)
    expect(response).to have_http_status(:ok)
    target[:revision] = job.reload.entity_revision.to_s
    expect(options("assignEpic").fetch("choices").map(&:first)).not_to include(epic.id)
    plan("assignEpic", epic.id)
    expect(response).to have_http_status(:conflict)
    expect(job.reload.epic_id).to be_nil
    expect(job.dependencies.sole.depends_on_epic).to eq(epic)
  end

  it "rejects the current Epic as a prerequisite after assignment" do
    epic = Factories.epic(repository:)
    plan("assignEpic", epic.id)
    expect(response).to have_http_status(:ok)
    target[:revision] = job.reload.entity_revision.to_s
    plan("addEpicDependency", epic.id)
    expect(response).to have_http_status(:conflict)
    expect(job.reload.epic).to eq(epic)
    expect(job.dependencies).to be_empty
  end

  it "persists personal pins and priority through the guarded product endpoints" do
    post "#{path}/pin", params: guard("pin"), as: :json
    expect(response).to have_http_status(:ok)
    expect(user.job_pins.exists?(job:)).to be(true)
    expect(discover).to include("unpin")
    expect(discover(nil)).not_to include("pin")
    expect(lookup("unpin")).to eq([ job.id.to_s ])
    post "#{path}/pin", params: guard("pin"), as: :json
    expect(response).to have_http_status(:conflict)
    patch "#{path}/priority", params: guard("priority").merge(priority: "high"), as: :json
    expect(response).to have_http_status(:ok)
    expect(job.reload.priority).to eq("high")
  end

  it "rejects stale assignments, archived Epics and mismatched accounts" do
    epic = Factories.epic(repository:)
    post "#{path}/collaboration/options", params: context.merge(command: "assignEpic", target:, account: -1), as: :json
    expect(response).to have_http_status(:conflict)
    plan("assignEpic", Factories.epic(repository:, state: "archived").id)
    expect(response).to have_http_status(:conflict)
    plan("assignEpic", epic.id)
    expect(response).to have_http_status(:ok)
    expect(job.reload.epic).to eq(epic)
    plan("removeEpic", epic.id)
    expect(response).to have_http_status(:conflict)
    expect(job.reload.epic).to eq(epic)
  end

  it "rolls a cyclic replacement back and preserves satisfaction mode on success" do
    original = Factories.job_record(repository:, issue_number: 43)
    replacement = Factories.job_record(repository:, issue_number: 44)
    cycle = Factories.job_record(repository:, issue_number: 45)
    old = job.dependencies.create!(depends_on_job: original, source: "manual", satisfaction_mode: "landed")
    cycle.dependencies.create!(depends_on_job: job, source: "manual")
    plan("replace", cycle.id, remove: old.id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(job.dependencies.reload).to include(old)
    plan("replace", replacement.id, remove: old.id)
    expect(response).to have_http_status(:ok)
    expect(job.dependencies.reload).to contain_exactly(have_attributes(depends_on_job: replacement, satisfaction_mode: "landed"))
  end

  def options(command, query: "")
    post "#{path}/collaboration/options", params: context.merge(command:, target:, query:), as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  it "shows only readable relationship choices and respects manual dependency ownership" do
    other = Factories.job_record(repository:, issue_number: 50)
    parsed = Factories.job_record(repository:, issue_number: 51)
    private_job = Factories.job_record
    job.dependencies.create!(depends_on_job: parsed, source: "parsed")
    expect(discover).not_to include("removeDependency", "replace")
    expect(options("addDependency").fetch("choices").map(&:first)).to contain_exactly(other.id)
    plan("addDependency", private_job.id)
    expect(response).to have_http_status(:not_found)
    plan("addDependency", other.id)
    expect(response).to have_http_status(:ok)
    expect(job.dependencies.reload.manual.pluck(:depends_on_job_id)).to eq([ other.id ])
    expect(job.reload.entity_revision.to_s).not_to eq(target[:revision])
  end

  it "offers active Epics and adds a manual Epic dependency" do
    epic = Factories.epic(repository:)
    expect(options("addEpicDependency").fetch("choices").map(&:first)).to include(epic.id)
    plan("addEpicDependency", epic.id)
    expect(response).to have_http_status(:ok)
    expect(job.dependencies.reload.manual.pluck(:depends_on_epic_id)).to include(epic.id)
    expect(discover(target.merge(revision: job.reload.entity_revision.to_s))).to include("removeEpicDependency")
  end

  it "uses configured tracks and rejects a fabricated track or stale revision" do
    track = options("track").fetch("choices").first.first
    plan("track", "unknown-track")
    expect(response).to have_http_status(:conflict)
    plan("track", track)
    expect(response).to have_http_status(:ok)
    expect(job.reload.delivery_track).to eq(track)
    plan("track", "")
    expect(response).to have_http_status(:conflict)
  end

  it "reports a pause to the execution owner without exposing administrative diagnostics" do
    job.update!(manual_paused: true)
    expect(options("stuck").fetch("summary")).to eq(I18n.t("job_actions.paused"))
    expect(options("priority").fetch("current")).to eq(job.priority)
    expect(options("provider").fetch("choices").map(&:first)).to include("default")
    expect(options("stack").fetch("choices").map(&:first)).to match_array(Job::STACK_BASES)
  end

  it "keeps owner assignment administrative and limits its choices to repository members" do
    outsider = Factories.user
    post "#{path}/collaboration/options", params: context.merge(command: "owner", target:), as: :json
    expect(response).to have_http_status(:conflict)
    RepositoryMembership.create!(repository:, user: admin, role: "read")
    sign_in_as(admin)
    post "#{path}/collaboration/options", params: context.merge(command: "owner", target:, account: admin.id), as: :json
    ids = response.parsed_body.fetch("choices").map(&:first)
    expect(ids).to include(user.id)
    expect(ids).not_to include(outsider.id)
  end

  it "does not grant execution rights to a reader or to an explicit target from another account" do
    reader = Factories.user
    RepositoryMembership.create!(repository:, user: reader, role: "read")
    sign_in_as(reader)
    post "/api/v1/app/actions/discover", params: context.merge(current: target, account: reader.id), as: :json
    keys = response.parsed_body.fetch("rows").pluck("key")
    expect(keys).to include("identifier", "link")
    expect(keys).not_to include("feedback", "claim", "stuck", "track", "priority", "move")
    patch "#{path}/priority", params: guard("priority").merge(priority: "high"), as: :json
    expect(response).to have_http_status(:conflict)
    expect(job.reload.priority).not_to eq("high")
  end

  it "refreshes claim and tag actions after writes" do
    post "#{path}/claim", params: guard("claim"), as: :json
    expect(response).to have_http_status(:ok)
    expect(job.reload.claimed_by_user).to eq(user)
    target[:revision] = job.entity_revision.to_s
    expect(discover).to include("release")
    delete "#{path}/claim", params: guard("release"), as: :json
    expect(job.reload.claimed_by_user).to be_nil
    target[:revision] = job.entity_revision.to_s
    post "#{path}/tags", params: guard("addTag").merge(tag_name: "Planning"), as: :json
    expect(response).to have_http_status(:ok)
    target[:revision] = job.reload.entity_revision.to_s
    expect(discover).to include("removeTag")
    id = options("removeTag").fetch("choices").first.first
    delete "#{path}/tags/#{id}", params: guard("removeTag"), as: :json
    expect(job.tags.reload).to be_empty
  end

  it "offers answers only while a question is still active for this Job" do
    active = Factories.job_with_run(repository:, issue_number: 53, state: "running")
    question = AgentQuestion.create!(run: active.initial_run, asked_at: Time.current,
      questions: [ { "question" => "Ready?", "options" => nil, "multiple" => false } ])
    current = target.merge(id: active.id.to_s, revision: active.reload.entity_revision.to_s)
    expect(discover(current)).to include("answer")
    expect(lookup("answer")).to eq([ active.id.to_s ])
    post "/api/v1/app/agent_questions/#{question.id}/answer", params: guard("answer").merge(answers: [ "Yes" ]), as: :json
    expect(response).to have_http_status(:conflict)
    question.withdraw!
    expect(discover(current)).not_to include("answer")
    expect(discover(nil)).not_to include("answer")
  end

  it "withdraws reversal when disabled and binds confirmation to the verified plan" do
    job.update!(state: "closed", closure_reason: "pr_merged", landed_sha: "landed")
    expect(discover).not_to include("plan", "unland")
    enable_unlanding!
    with_landed_commit(job) do |sha|
      target[:revision] = job.reload.entity_revision.to_s
      expect(discover).to include("plan", "unland")
      expect(lookup("plan")).to eq([ job.id.to_s ])
      get "#{path}/unland", params: guard("unland")
      expect(response.parsed_body.fetch("commits")).to eq([ sha ])
      review = response.parsed_body.fetch("review")
      post "#{path}/unland", params: guard("unland").merge(review: "stale"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(job.rollback_jobs).to be_empty
      post "#{path}/unland", params: guard("unland").merge(review:), as: :json
      expect(response).to have_http_status(:created)
      expect(job.rollback_jobs.reload.sole.user).to eq(user)
      expect(discover(nil)).not_to include("plan", "unland")
    end
  end

  it "limits feedback and failure explanation to the right state and preserves the discussion context" do
    job.update!(state: "failed")
    expect(discover).to include("feedback", "failure")
    expect(lookup("failure")).to eq([ job.id.to_s ])
    post "#{path}/start_chat", params: guard("failure").merge(message: "Explain this failure"), as: :json
    expect(response).to have_http_status(:ok)
    expect(job.reload.discussion_chat.chat_attachments.pluck(:attachable_id)).to include(job.id)
    expect(discover).not_to include("discussion")
    expect(discover(nil)).not_to include("discussion")
    expect(lookup("failure")).to eq([ job.id.to_s ])
  end

  it "checks validity before putting invalid work back in the queue" do
    post "#{path}/mark_valid", params: guard("valid"), as: :json
    expect(response).to have_http_status(:conflict)
    job.update!(validity: "duplicate")
    target[:revision] = job.entity_revision.to_s
    expect(discover).to include("valid")
    post "#{path}/mark_valid", params: guard("valid"), as: :json
    expect(response).to have_http_status(:ok)
    expect(job.reload.validity).to eq("valid")
  end

  it "requires the reviewed Epic when removing an assignment" do
    epic = Factories.epic(repository:)
    job.update!(epic:)
    expect(options("removeEpic").fetch("choices").map(&:first)).to eq([ epic.id ])
    plan("removeEpic", Factories.epic(repository:).id)
    expect(response).to have_http_status(:conflict)
    expect(job.reload.epic).to eq(epic)
    plan("removeEpic", epic.id)
    expect(response).to have_http_status(:ok)
    expect(job.reload.epic_id).to be_nil
  end

  it "creates a real feedback workflow only for the reviewed revision" do
    job.update!(state: "implemented")
    body = guard("feedback").merge(body: "Check the query", expected_revision: target[:revision])
    post "#{path}/chat_feedback", params: body, as: :json
    expect(response).to have_http_status(:created)
    expect(job.workflows.find(response.parsed_body.dig("workflow", "id")).trigger_kind).to eq("chat_feedback")
    expect(job.job_chat_feedbacks.sole.feedback).to eq("Check the query")
    post "#{path}/chat_feedback", params: body, as: :json
    expect(response).to have_http_status(:conflict)
  end
end
