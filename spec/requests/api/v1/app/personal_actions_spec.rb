require "rails_helper"
require "support/app_user_broadcasts"

RSpec.describe "Personal actions", type: :request do
  include AppUserBroadcasts

  let(:user) { Factories.user(admin: false) }
  let(:account) { { action_account: user.id.to_s } }

  before do
    Factories.user(admin: true)
    sign_in_as(user)
  end

  def read(surface, command = nil, current: nil, query: "")
    params = { account: user.id, provider: "core.personal", route: "/", selection: [], command:, query:, current:,
               focus: { type: surface, id: "panel", revision: "1" } }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params:, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "does not publish single or bulk read events for rolled-back actions", :app_events do
    item = user.notifications.create!(kind: "job_failed", body: "Build")
    revision = read("inbox", "mark_read").sole.fetch("revision")
    events = user_broadcasts(user) do
      ApplicationRecord.transaction(requires_new: true) do
        patch "/api/v1/app/notifications/#{item.id}/mark_read", params: account.merge(action_revision: revision), as: :json
        expect(response).to have_http_status(:ok)
        raise ActiveRecord::Rollback
      end
      ApplicationRecord.transaction(requires_new: true) do
        post "/api/v1/app/notifications/mark_all_read", params: account, as: :json
        expect(response).to have_http_status(:ok)
        raise ActiveRecord::Rollback
      end
    end
    expect(item.reload.read_at).to be_nil
    expect(events).not_to include(include("type" => "notification_read"))
  end

  it "scopes unread items, rejects stale choices and refreshes availability" do
    other = Factories.user.notifications.create!(kind: "job_failed", body: "Private")
    item = user.notifications.create!(kind: "job_failed", body: "Build")
    choice = read("inbox", "mark_read").sole
    expect(choice["id"]).to eq(item.id.to_s)
    path = "/api/v1/app/notifications/#{item.id}/mark_read"
    params = account.merge(action_revision: choice["revision"])
    patch path, params:, as: :json
    expect(item.reload.read_at).to be_present
    patch path, params:, as: :json
    expect(response).to have_http_status(:conflict)
    expect(read("inbox")).to include(include("key" => "mark_all_read", "disabled" => be_present))
    expect(other.reload.read_at).to be_nil
  end

  it "keeps tag updates personal and rejects changed revisions and accounts" do
    tag = Factories.tag(user:)
    Factories.tag
    choice = read("tag_manager", "rename_tag").sole
    params = account.merge(action_revision: choice["revision"], tag: { name: "Revised" })
    path = "/api/v1/app/tags/#{tag.id}"
    patch path, params: params.merge(action_account: "-1"), as: :json
    expect(response).to have_http_status(:conflict)
    patch path, params:, as: :json
    expect(tag.reload.name).to eq("Revised")
    delete path, params: params.except(:tag), as: :json
    expect(response).to have_http_status(:conflict)
    expect(tag.reload.name).to eq("Revised")
  end

  it "offers selectable sources but only edits owned custom themes" do
    mine = Factories.theme(owner_user: user)
    other = Factories.theme(owner_user: Factories.user)
    built_in = Factories.theme(built_in: true)
    expect(read("theme_editor", "edit_theme").sole["id"]).to eq(mine.id.to_s)
    sources = read("theme_editor", "duplicate_theme").pluck("id")
    expect(sources).to include(mine.id.to_s, built_in.id.to_s)
    expect(sources).not_to include(other.id.to_s)
    choice = read("theme_editor", "delete_theme").sole
    %w[duplicate_theme_from export_theme_from].each do |key|
      expect(read("theme_editor", key, current: choice).pluck("id")).to match_array(sources)
    end
    mine.update!(name: "Changed")
    expect(read("theme_editor", current: choice).pluck("key")).not_to include("delete_theme")
    delete "/api/v1/app/themes/#{mine.id}", params: account.merge(action_revision: choice["revision"]), as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "restricts membership choices to manageable teams, excludes the last owner and rechecks access" do
    team = Team.create!(name: "Operators")
    owner = team.team_memberships.create!(user:, role: "owner")
    member = team.team_memberships.create!(user: Factories.user, role: "member")
    visible = Team.create!(name: "Readers")
    visible.team_memberships.create!(user:, role: "member")
    expect(read("team_manager", "edit_team").sole["id"]).to eq(team.id.to_s)
    choice = read("team_manager", "change_role").sole
    expect(choice["id"]).to eq("#{team.id}/#{member.id}")
    path = "/api/v1/app/teams/#{team.id}/memberships/#{member.id}"
    params = account.merge(action_revision: choice["revision"], role: "owner")
    patch path, params:, as: :json
    expect(member.reload.role).to eq("owner")
    delete path, params:, as: :json
    expect(response).to have_http_status(:conflict)
    choice = read("team_manager", "remove_member", query: member.user.email_address).sole
    owner.update_role!("member")
    expect(read("team_manager").pluck("key")).to eq(["create_team"])
    delete path, params: account.merge(action_revision: choice["revision"]), as: :json
    expect(response).to have_http_status(:conflict)
    expect(member.reload.role).to eq("owner")
  end

  it "rejects a replay but allows an intentional second copy of the same saved theme" do
    base = Factories.theme(owner_user: user, tokens: copyable_tokens)
    choice = read("theme_editor", "duplicate_theme").sole
    submission = account.merge(source_id: base.id, action_revision: choice["revision"], theme: { name: "Copy" }, submission_key: SecureRandom.uuid)
    post "/api/v1/app/themes", params: submission, as: :json
    expect(response).to have_http_status(:created)
    expect {
      post "/api/v1/app/themes", params: submission, as: :json
    }.not_to change { Theme.owned_custom_by(user).count }
    expect(response).to have_http_status(:conflict)
    expect {
      post "/api/v1/app/themes", params: submission.merge(submission_key: SecureRandom.uuid), as: :json
    }.to change { Theme.owned_custom_by(user).count }.by(1)
    expect(response).to have_http_status(:created)
  end

  def copyable_tokens
    tokens = Factories.theme_tokens.deep_dup
    tokens.each_value { |mode| mode.merge!("surface" => "#ffffff", "surface-raised" => "#ffffff", "on-brand" => "#ffffff") }
    tokens["shape"] = { "radius-panel" => "1rem" }
    tokens
  end

  it "copies saved themes with extended tokens, then rejects a stale reorder" do
    base = Factories.theme(owner_user: user, tokens: copyable_tokens)
    choice = read("theme_editor", "duplicate_theme").sole
    submission = account.merge(source_id: base.id, action_revision: choice["revision"], theme: { name: "Copy" }, submission_key: SecureRandom.uuid)
    post "/api/v1/app/themes", params: submission, as: :json
    expect(response).to have_http_status(:created)
    copy = Theme.owned_custom_by(user).find(response.parsed_body.dig("theme", "id"))
    expect(copy.tokens).to eq(base.tokens)
    expect(copy.name).to eq("Copy")
    get "/api/v1/app/themes", params: account.merge(full: 1)
    order = response.parsed_body.fetch("themes").reject { |theme| theme["built_in"] }.sort_by { |theme| theme["id"] }
    params = account.merge(ids: [ copy.id, base.id ], action_order: order.map { |theme| [ theme["id"].to_s, theme["action_revision"] ] })
    patch "/api/v1/app/themes/reorder", params:, as: :json
    expect(response).to have_http_status(:ok)
    expect(copy.reload.position).to be < base.reload.position
    patch "/api/v1/app/themes/reorder", params: params.merge(ids: [ base.id, copy.id ]), as: :json
    expect(response).to have_http_status(:conflict)
    expect(copy.reload.position).to be < base.reload.position
  end

  it "allows an admin to manage a team without joining and blocks removing its only owner" do
    user.update!(global_role: "admin")
    team = Team.create!(name: "Design")
    team.team_memberships.create!(user: Factories.user, role: "owner")
    choice = read("team_manager", "add_member").sole
    expect(read("team_manager", current: choice)).to include(include("key" => "remove_member", "disabled" => be_present))
    person = Factories.user
    path = "/api/v1/app/teams/#{team.id}/memberships"
    post path, params: account.merge(action_revision: choice["revision"], email: person.email_address, role: "member"), as: :json
    expect(response).to have_http_status(:created)
    member = team.team_memberships.find_by!(user: person)
    target = read("team_manager", "remove_member", current: choice).sole
    delete "#{path}/#{member.id}", params: account.merge(action_revision: target["revision"]), as: :json
    expect(team.users.reload).not_to include(person)
  end

  it "marks only the active account's inbox read and returns a fresh list" do
    other = Factories.user.notifications.create!(kind: "job_failed", body: "Private")
    item = user.notifications.create!(kind: "job_failed", body: "Build")
    post "/api/v1/app/notifications/mark_all_read", params: account, as: :json
    expect(item.reload.read_at).to be_present
    expect(other.reload.read_at).to be_nil
    get "/api/v1/app/notifications", params: account
    expect(response.parsed_body).to include("unread_count" => 0)
  end
end
