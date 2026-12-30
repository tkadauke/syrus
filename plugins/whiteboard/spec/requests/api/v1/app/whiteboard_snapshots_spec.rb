require "rails_helper"
require_relative "../../../../support/whiteboard_events"

RSpec.describe "App API whiteboard snapshots", type: :request do
  include WhiteboardEvents

  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat) { ChatSession.create!(repository: repo, user: user) }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)
  def snapshots_path(chat_session) = "/api/v1/app/chats/#{chat_session.id}/whiteboard_snapshots"
  def snapshot_path(chat_session, snapshot) = "#{snapshots_path(chat_session)}/#{snapshot.id}"

  describe "GET /api/v1/app/chats/:chat_id/whiteboard_snapshots" do
    it "returns an empty list when the chat has no snapshots" do
      get snapshots_path(chat), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq(
        "v" => ApiVersion::CURRENT,
        "whiteboard_snapshots" => [],
        "pagination" => { "page" => 1, "per_page" => 30, "total" => 0, "total_pages" => 0, "has_next_page" => false, "has_previous_page" => false }
      )
    end

    it "returns snapshots for the chat newest first without scene JSON" do
      older = create_snapshot(
        chat_session: chat,
        name: "First save",
        snapshot_kind: "manual",
        scene_json: { "elements" => [ { "id" => "a" }, { "id" => "b" } ], "appState" => {}, "files" => {} },
        created_at: Time.zone.local(2026, 6, 25, 14, 30, 0)
      )
      newer = create_snapshot(
        chat_session: chat,
        name: "Before clear - Jun 25 15:00",
        snapshot_kind: "auto_clear",
        scene_json: { "elements" => [ { "id" => "c" } ], "appState" => {}, "files" => {} },
        created_at: Time.zone.local(2026, 6, 25, 15, 0, 0)
      )

      get snapshots_path(chat), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("whiteboard_snapshots")).to eq(
        [
          {
            "id" => newer.id,
            "name" => "Before clear - Jun 25 15:00",
            "snapshot_kind" => "auto_clear",
            "element_count" => 1,
            "created_at" => "2026-06-25T15:00:00Z"
          },
          {
            "id" => older.id,
            "name" => "First save",
            "snapshot_kind" => "manual",
            "element_count" => 2,
            "created_at" => "2026-06-25T14:30:00Z"
          }
        ]
      )
      expect(parse_body.fetch("v")).to eq(ApiVersion::CURRENT)
      expect(parse_body.fetch("pagination")).to include("page" => 1, "total" => 2, "has_next_page" => false)
    end

    it "paginates snapshots in a stable order" do
      created_at = Time.zone.local(2026, 6, 25, 15, 0, 0)
      snapshots = 31.times.map { |index| create_snapshot(chat_session: chat, name: "Save #{index}", created_at: created_at) }

      get snapshots_path(chat), params: { page: 2 }, as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("whiteboard_snapshots").pluck("id")).to eq([ snapshots.first.id ])
      expect(parse_body.fetch("pagination")).to include(
        "page" => 2, "per_page" => 30, "total" => 31, "total_pages" => 2,
        "has_next_page" => false, "has_previous_page" => true
      )
    end
  end

  describe "GET /api/v1/app/chats/:chat_id/whiteboard_snapshots/:id" do
    it "returns the full snapshot including scene JSON" do
      scene_json = {
        "elements" => [ { "id" => "box-1", "type" => "rectangle" } ],
        "appState" => { "viewBackgroundColor" => "#ffffff" },
        "files" => { "file-1" => { "id" => "file-1", "mimeType" => "image/png" } }
      }
      snapshot = create_snapshot(
        chat_session: chat,
        name: "Milestone",
        snapshot_kind: "manual",
        scene_json: scene_json,
        created_at: Time.zone.local(2026, 6, 25, 16, 0, 0)
      )

      get snapshot_path(chat, snapshot), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq(
        "v" => ApiVersion::CURRENT,
        "id" => snapshot.id,
        "name" => "Milestone",
        "snapshot_kind" => "manual",
        "element_count" => 1,
        "created_at" => "2026-06-25T16:00:00Z",
        "scene_json" => scene_json
      )
    end

    it "returns not found when the snapshot does not exist" do
      get "#{snapshots_path(chat)}/999999", as: :json

      expect(response).to have_http_status(:not_found)
    end

    it "returns not found for a snapshot from another chat" do
      other_chat = ChatSession.create!(repository: repo, user: user)
      snapshot = create_snapshot(
        chat_session: other_chat,
        name: "Other chat",
        scene_json: { "elements" => [ { "id" => "private-box" } ], "appState" => {}, "files" => {} }
      )

      get snapshot_path(chat, snapshot), as: :json

      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("private-box")
    end
  end

  describe "POST /api/v1/app/chats/:chat_id/whiteboard_snapshots" do
    it "creates a snapshot for the chat and broadcasts the list change" do
      scene_json = {
        "elements" => [ { "id" => "box-1", "type" => "rectangle" } ],
        "appState" => { "viewBackgroundColor" => "#ffffff" },
        "files" => {}
      }
      events = whiteboard_events(chat, "whiteboard_snapshots") do
        post snapshots_path(chat), params: {
          scene_json: scene_json,
          snapshot_kind: "auto_before_load",
          name: "Before load - Jun 26 10:00"
        }, as: :json
      end
      expect(events).to contain_exactly(include(
        "type" => "updated", "payload" => include("action" => "whiteboard_snapshots_changed")
      ))

      snapshot = Whiteboard::Snapshot.for(chat).first
      expect(response).to have_http_status(:created)
      expect(parse_body).to include(
        "id" => snapshot.id,
        "name" => "Before load - Jun 26 10:00",
        "snapshot_kind" => "auto_before_load",
        "element_count" => 1
      )
      expect(parse_body).not_to have_key("scene_json")
    end


    it "paginates snapshots" do
      snapshots = Array.new(31) { |index| create_snapshot(name: "Snapshot #{index}") }

      get snapshots_path(chat), params: { page: 2 }, as: :json

      expect(parse_body.fetch("whiteboard_snapshots")).to contain_exactly(include("id" => snapshots.first.id))
      expect(parse_body.fetch("pagination")).to include(
        "page" => 2, "total" => 31, "has_next_page" => false, "has_previous_page" => true
      )
    end
  end

  def create_snapshot(chat_session: chat, name: "Snapshot", scene_json: { "elements" => [] }, snapshot_kind: "manual", created_at: nil)
    create = -> { Whiteboard::Snapshot.create_from_scene!(chat_session:, name:, scene: scene_json, kind: snapshot_kind) }
    created_at ? travel_to(created_at) { create.call } : create.call
  end
end
