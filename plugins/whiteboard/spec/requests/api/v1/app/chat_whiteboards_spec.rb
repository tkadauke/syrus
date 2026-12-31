require "rails_helper"
require_relative "../../../../support/whiteboard_events"

RSpec.describe "App API chat whiteboards", type: :request do
  include WhiteboardEvents

  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat) { ChatSession.create!(repository: repo, user: user) }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)
  def whiteboard_path(chat_session) = "/api/v1/app/chats/#{chat_session.id}/whiteboard"
  def element(id) = { "id" => id, "type" => "rectangle" }

  describe "GET /api/v1/app/chats/:id/whiteboard" do
    it "does not let a chat invocation token read another accessible chat", :skip_sign_in do
      other_chat = ChatSession.create!(repository: repo, user: user)
      token = McpInvocationContext.issue_for_app_chat(chat)

      get whiteboard_path(other_chat), headers: { "Authorization" => "Bearer #{token}" }, as: :json

      expect(response).to have_http_status(:not_found)
    end

    it "returns the empty default state without creating a whiteboard" do
      expect {
        get whiteboard_path(chat), as: :json
      }.not_to change(Whiteboard::Board, :count)

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq("v" => ApiVersion::CURRENT, "scene_json" => { "elements" => [], "appState" => {} }, "version" => 0)
    end

    it "returns the current whiteboard state" do
      Whiteboard::Board.create!(chat_session: chat,
        scene_json: {
          "elements" => [ { "id" => "rect-1", "type" => "rectangle" } ],
          "appState" => { "viewBackgroundColor" => "#ffffff" },
          "files" => { "file-1" => { "id" => "file-1", "dataURL" => "data:image/png;base64,abc" } }
        },
        version: 7
      )

      get whiteboard_path(chat), as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq(
        "v" => ApiVersion::CURRENT,
        "scene_json" => {
          "elements" => [ { "id" => "rect-1", "type" => "rectangle" } ],
          "appState" => { "viewBackgroundColor" => "#ffffff" }
        },
        "version" => 7
      )
    end

    it "returns only the version when requested and honors the version ETag" do
      Whiteboard::Board.create!(chat_session: chat, version: 7)

      get whiteboard_path(chat), params: { fields: "version" }, as: :json
      etag = response.headers.fetch("ETag")
      expect(parse_body).to eq("v" => ApiVersion::CURRENT, "version" => 7)

      get whiteboard_path(chat), params: { fields: "version" }, headers: { "If-None-Match" => etag }, as: :json
      expect(response).to have_http_status(:not_modified)
    end

    it "loads files separately from the scene" do
      Whiteboard::Board.create!(chat_session: chat, scene_json: { "elements" => [], "appState" => {}, "files" => { "image" => { "dataURL" => "data:image/png;base64,abc" } } })

      get "#{whiteboard_path(chat)}/files", as: :json

      expect(parse_body).to eq("v" => ApiVersion::CURRENT, "files" => { "image" => { "dataURL" => "data:image/png;base64,abc" } })
    end

    it "blocks reads for chats owned by another user" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "other", name: "private")
      other_chat = ChatSession.create!(repository: other_repo, user: other_user)
      Whiteboard::Board.create!(chat_session: other_chat,
        scene_json: { "elements" => [ { "id" => "private-box" } ], "appState" => {}, "files" => {} },
        version: 4
      )

      get whiteboard_path(other_chat), as: :json

      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("private-box")
    end
  end

  describe "PATCH /api/v1/app/chats/:id/whiteboard" do
    it "creates a missing whiteboard, updates matching versions, and emits UI updates" do
      elements = [ { "id" => "box-1", "type" => "rectangle", "x" => 12 } ]
      app_state = { "viewBackgroundColor" => "#ffffff" }
      files = { "file-1" => { "id" => "file-1", "dataURL" => "data:image/png;base64,abc" } }

      events = whiteboard_events(chat) do
        expect {
          patch whiteboard_path(chat),
                params: { elements: elements, appState: app_state, files: files, expected_version: 0 },
                as: :json
        }.to change(Whiteboard::Board, :count).by(1)
      end
      expect(events).to contain_exactly(include(
        "type" => "updated",
        "payload" => include("elements" => elements, "appState" => app_state, "files" => files, "version" => 1)
      ))

      whiteboard = Whiteboard::Board.for(chat.reload)
      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq("v" => ApiVersion::CURRENT, "version" => 1)
      expect(whiteboard.scene_json).to eq("elements" => elements, "appState" => app_state, "files" => files)
      expect(whiteboard.version).to eq(1)
      expect(whiteboard.last_edited_at).to be_present
    end

    it "rejects updates beyond the element limit with a structured error" do
      elements = Array.new(Whiteboard::Board::MAX_ELEMENTS + 1) { |index| element("shape-#{index}") }

      events = whiteboard_events(chat) do
        expect {
          patch whiteboard_path(chat),
                params: { elements: elements, expected_version: 0 },
                as: :json
        }.not_to change(Whiteboard::Board, :count)
      end
      expect(events).to be_empty

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body).to eq(
        "v" => ApiVersion::CURRENT,
        "error" => {
          "code" => "element_limit",
          "message" => Whiteboard::Board.element_limit_message
        }
      )
    end

    it "returns conflict and the current state when the expected version is stale" do
      whiteboard = Whiteboard::Board.create!(chat_session: chat,
        scene_json: { "elements" => [ { "id" => "current" } ] },
        version: 3
      )

      events = whiteboard_events(chat) do
        patch whiteboard_path(chat),
              params: { elements: [ { "id" => "stale" } ], expected_version: 2 },
              as: :json
      end
      expect(events).to be_empty

      expect(response).to have_http_status(:conflict)
      expect(parse_body).to eq("v" => ApiVersion::CURRENT, "scene_json" => { "elements" => [ { "id" => "current" } ], "appState" => {}, "files" => {} }, "version" => 3)
      expect(whiteboard.reload.scene_json).to eq("elements" => [ { "id" => "current" } ])
      expect(whiteboard.version).to eq(3)
    end

    # Regression: the UI save locked the chat session row while the agent's
    # draw tools (Canvas.mutate) lock the board row, so they did not exclude
    # each other. A save that read the board before an agent draw committed
    # compared against the old version and then overwrote the agent's shape.
    it "does not overwrite an agent edit committed after the save read the board" do
      board = Whiteboard::Board.create!(chat_session: chat, scene_json: { "elements" => [ element("first") ] }, version: 1)
      # Commit the agent edit after the request materializes its first board.
      edited = false
      after_read = lambda do |event|
        next if edited || event.payload[:class_name] != Whiteboard::Board.name

        edited = true
        Whiteboard::Canvas.mutate(chat, "draw_shape", {}) do |elements, _scene|
          elements << element("agent-shape")
          {}
        end
      end

      ActiveSupport::Notifications.subscribed(after_read, "instantiation.active_record") do
        patch whiteboard_path(chat), params: { elements: [ element("first"), element("user-shape") ], expected_version: 1 }, as: :json
      end

      expect(response).to have_http_status(:conflict)
      expect(board.reload.elements.map { |e| e["id"] }).to include("agent-shape")
    end

    it "blocks access to chats owned by another user" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "other", name: "private")
      other_chat = ChatSession.create!(repository: other_repo, user: other_user)

      patch whiteboard_path(other_chat),
            params: { elements: [], expected_version: 0 },
            as: :json

      expect(response).to have_http_status(:not_found)
    end
  end
end
