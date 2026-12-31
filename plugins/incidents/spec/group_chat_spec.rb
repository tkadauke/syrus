require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident group chats", type: :request do
  include ActiveJob::TestHelper
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repo, conversation_kind: "group") }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  let(:png) { Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=") }

  let(:member) { Factories.user(admin: false) }
  let(:outsider) { Factories.user(admin: false) }
  let(:link) { { group_id: chat.id, idempotency_key: "link" } }

  def submit(fields, suffix = "", status: 200)
    post "#{path}/chat#{suffix}", params: fields, as: :json
    expect(response.status).to eq(status), response.body
    response.parsed_body
  end

  def message(text = "Selected")
    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: text } }
    expect(response.status).to eq(200)
    chat.messages.last
  end

  before do
    chat.chat_participants.create!(user: outsider, role: "member")
    RepositoryMembership.create!(user: member, repository: repo, role: "read")
  end

  it "localizes the linked incidents tab for the viewer" do
    I18n.with_locale(:de) do
      expect(Incidents::WorkspaceTabs.workspace_tabs.sole).to include(label: "Vorfälle", label_key: "incidents:title")
    end
  end

  it "creates one empty group with the selected reader and preserves mention gating on both delivery paths" do
    fields = { member_id: member.id, idempotency_key: "create" }
    submit(fields.merge(member_id: outsider.id), status: 422)
    result = submit(fields)
    expect(submit(fields)).to eq(result)
    group = ChatSession.find(result.fetch("group_id"))
    expect(group.participants).to contain_exactly(user, member)
    expect(group.messages).to be_empty
    expect(incident.reload.incident_repositories.size).to eq(1)
    %w[message queued_messages].each do |endpoint|
      expect {
        post "/api/v1/app/chats/#{group.id}/#{endpoint}", params: { chat_message: { text: "Checking" } }
      }.to change(group.messages, :count).by(1)
      expect(group.reload).not_to be_turn_in_flight
      expect(ChatTurnJob).not_to have_been_enqueued
    end
    post "/api/v1/app/chats/#{group.id}/message", params: { chat_message: { text: "@syrus help" } }
    expect(ChatTurnJob).to have_been_enqueued
  end

  it "keeps history, membership and incident context separate for mismatched audiences" do
    message("Private")
    submit(link)
    Incidents::SearchIndex.rebuild!
    expect(Incidents::SearchIndex.search("Private", user: user)).to be_empty
    expect(Incidents::TimelineEntry.count).to eq(0)
    expect(chat.participants).to contain_exactly(user, outsider)
    [ user, member, outsider ].each do |viewer|
      sign_in_as(viewer)
      get "/api/v1/app/incident_chats/#{chat.id}"
      expect(response.parsed_body.fetch("incidents").pluck("display_id")).to eq(viewer == user ? [ incident.display_id ] : [])
      unless viewer == member
        get "/api/v1/app/chats/#{chat.id}"
        expect(response.parsed_body.fetch("workspace_tabs").pluck("id").include?("incidents.linked")).to eq(viewer == user)
      end
      get "#{path}/chat"
      expect(response.status).to eq(viewer == user ? 200 : 404)
      expect(response.body).not_to include("Private")
    end
  end

  it "rejects direct chats, unrelated groups and messages outside the linked group" do
    direct = ChatSession.create!(user: user)
    other = ChatSession.create!(user: member, conversation_kind: "group")
    [ direct, other ].each { |candidate| submit(link.merge(group_id: candidate.id), status: 404) }
    submit(link)
    foreign = direct.messages.create!(role: "user", sender_user: user, content: { "text" => "Private" },
      skip_turn_trigger: !direct.should_trigger_agent?("Private"))
    submit({ message_id: foreign.id }, "/preview", status: 404)
    row = message
    row.soft_delete_by!(user)
    submit({ message_id: row.id }, "/preview", status: 404)
  end

  it "rechecks incident access for chat context and confirmation even when chat membership remains" do
    submit(link)
    chat.chat_participants.create!(user: member, role: "member")
    selected = { message_id: message.id }
    sign_in_as(member)
    preview = submit(selected, "/preview")
    RepositoryMembership.find_by!(repository: repo, user: member).destroy!
    get "/api/v1/app/incident_chats/#{chat.id}"
    expect(response.parsed_body.fetch("incidents")).to be_empty
    submit(selected.merge(revision: preview["revision"], confirmed: true), "/promote", status: 404)
    expect(Incidents::TimelineEntry.count).to eq(0)
  end

  it "binds human confirmation to the selected text, author, audience and live membership" do
    submit(link)
    row = message
    selected = { message_id: row.id }
    preview = submit(selected, "/preview")
    expect(preview).to include("outside_chat" => 1, "readers" => 2)
    expect(preview["body"]).to include(user.display_name, "Selected", "CHAT-#{chat.id}")
    confirmation = selected.merge(revision: preview.fetch("revision"), confirmed: true)
    submit(confirmation.except(:confirmed), "/promote", status: 403)
    submit(confirmation.merge(message_id: message("Other").id), "/promote", status: 409)
    RepositoryMembership.create!(user: outsider, repository: repo, role: "read")
    submit(confirmation, "/promote", status: 409)
    expect(Incidents::TimelineEntry.count).to eq(0)
    confirmation[:revision] = submit(selected, "/preview").fetch("revision")
    2.times { submit(confirmation, "/promote") }
    expect(Incidents::TimelineEntry.sole.body).to eq(preview["body"])
    chat.chat_participants.find_by!(user: user).destroy!
    submit(confirmation, "/promote", status: 404)
    submit(selected, "/preview", status: 404)
  end

  it "copies only the selected image and preserves the incident when chat is unavailable" do
    submit(link)
    row = message("Do not copy")
    attachment = chat.chat_file_attachments.create!(attachable: row, name: "chart.png",
      file: { io: StringIO.new(png), filename: "chart.png", content_type: "image/png" })
    selected = { message_id: row.id, attachment_id: attachment.id }
    preview = submit(selected, "/preview")
    expect(preview["image"]).to eq("data:image/png;base64,#{Base64.strict_encode64(png)}")
    expect(preview["body"]).not_to include("Do not copy")
    submit(selected.merge(confirmed: true, revision: preview["revision"]), "/promote")
    upload = Incidents::Upload.sole
    expect(upload.file.blob).not_to eq(attachment.file.blob)
    expect(upload.file.download).to eq(png)
    chat.update!(deleted_at: Time.current)
    get "#{path}/chat"
    expect(response.status).to eq(404)
    get path
    expect(response.status).to eq(200)
  end

  it "limits tools to scoped connections and source previews without confirmation authority" do
    tools = Incidents::ChatToolSet.new
    call = ->(name, args, source = chat) {
      tools.handle(name, args.merge(incident: incident.display_id), { chat_session: source })
    }
    expect(call.call("connect_incident_chat", link).error?).to be_falsey
    selected = { message_id: message.id }
    expect(call.call("preview_incident_chat", selected).error?).to be_falsey
    expect(call.call("preview_incident_chat", selected.merge(confirmed: true)).error?).to be(true)
    other = ChatSession.create!(user: user, repository: repo)
    expect(call.call("preview_incident_chat", selected, other).error?).to be(true)
    expect(Incidents::TimelineEntry.count).to eq(0)
  end
end
