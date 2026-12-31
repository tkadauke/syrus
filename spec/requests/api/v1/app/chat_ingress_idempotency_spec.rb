require "rails_helper"

RSpec.describe "Chat ingress idempotency", type: :request do
  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }

  let_it_be(:chat) { ChatSession.create!(user: user) }

  before { sign_in_as(user) }

  it "replays a successful message send without repeating its effects" do
    key = SecureRandom.uuid
    params = { client_idempotency_key: key, chat_message: { text: "Only once" } }
    receipt_statuses = []
    on_enqueue = lambda do |event|
      next unless event.payload[:job].is_a?(ChatTurnJob)

      receipt_statuses << ChatIngressReceipt.find_by(sender_user: user, idempotency_key: key)&.response_status
    end

    expect {
      ActiveSupport::Notifications.subscribed(on_enqueue, "enqueue.active_job") do
        post "/api/v1/app/chats/#{chat.id}/message", params: params
      end
    }.to change(ChatMessage, :count).by(1)
      .and change(ChatIngressReceipt, :count).by(1)
      .and have_enqueued_job(ChatTurnJob).once
    expect(receipt_statuses).to eq([ 200 ])
    first_body = response.parsed_body

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: params
    }.not_to change(ChatMessage, :count)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq(first_body)
    expect(ChatTurnJob).to have_been_enqueued.once
  end

  it "reports delivery only for the current user's receipt in an accessible chat" do
    key = SecureRandom.uuid
    post "/api/v1/app/chats/#{chat.id}/message", params: { client_idempotency_key: key, chat_message: { text: "Delivered once" } }

    get "/api/v1/app/chats/#{chat.id}/message_delivery", params: { client_idempotency_key: key }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("delivered" => true, "v" => 1)

    get "/api/v1/app/chats/#{chat.id}/message_delivery", params: { client_idempotency_key: SecureRandom.uuid }
    expect(response.parsed_body).to eq("delivered" => false, "v" => 1)

    other_user = Factories.user
    other_chat = ChatSession.create!(user: other_user)
    get "/api/v1/app/chats/#{other_chat.id}/message_delivery", params: { client_idempotency_key: key }
    expect(response).to have_http_status(:not_found)
  end

  it "releases the key after an unsuccessful response so the send can be retried" do
    key = SecureRandom.uuid
    params = { client_idempotency_key: key, chat_message: { text: "Retry this" } }
    attachment = chat.chat_file_attachments.build(name: "notes.txt")
    attachment.file.attach(io: StringIO.new("note"), filename: "notes.txt", content_type: "text/plain")
    attachment.save!
    params[:chat_message][:attachments] = [ { id: attachment.id } ]
    # The same request becomes valid after the attachment limit is restored.
    stub_const("ChatMessageParams::CHAT_ATTACHMENT_TOTAL_MAX_BYTES", 3)

    post "/api/v1/app/chats/#{chat.id}/message", params: params

    expect(response).to have_http_status(:unprocessable_content)
    expect(ChatIngressReceipt.find_by(idempotency_key: key)).to be_nil
    expect(chat.messages.where(client_idempotency_key: key)).to be_empty
    stub_const("ChatMessageParams::CHAT_ATTACHMENT_TOTAL_MAX_BYTES", 4)

    post "/api/v1/app/chats/#{chat.id}/message", params: params

    expect(response).to have_http_status(:ok)
    expect(chat.messages.where(client_idempotency_key: key).count).to eq(1)
    expect(ChatIngressReceipt.find_by!(idempotency_key: key).response_status).to eq(200)
  end

  it "rejects changed text or attachment identity for the same key" do
    key = SecureRandom.uuid
    stored = %w[one two].map do |name|
      record = chat.chat_file_attachments.build(name: "#{name}.txt", mime_type: "text/plain", byte_size: 1, checksum: "pending")
      record.file.attach(io: StringIO.new("1"), filename: "#{name}.txt", content_type: "text/plain")
      record.save!
      record
    end
    post "/api/v1/app/chats/#{chat.id}/message", params: {
      client_idempotency_key: key,
      chat_message: { text: "Original", attachments: [ { id: stored[0].id } ] }
    }

    post "/api/v1/app/chats/#{chat.id}/message", params: {
      client_idempotency_key: key,
      chat_message: { text: "Original", attachments: [ { id: stored[1].id } ] }
    }

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig("error", "code")).to eq("idempotency_conflict")
    expect(chat.messages.where(role: "user").count).to eq(1)
  end

  it "returns the original chat when initial creation is retried" do
    key = SecureRandom.uuid
    params = { client_idempotency_key: key, chat_message: { text: "Start once" } }

    expect { post "/api/v1/app/chats", params: params }.to change(ChatSession, :count).by(1)
    original_id = response.parsed_body.dig("chat", "id")
    expect(ChatTurnJob).to have_been_enqueued.once

    expect {
      post "/api/v1/app/chats", params: params
    }.not_to change(ChatSession, :count)
    expect(response.parsed_body.dig("chat", "id")).to eq(original_id)
    expect(ChatTurnJob).to have_been_enqueued.once
    expect(ChatTitleJob).to have_been_enqueued.once
  end

  it "replays a handled goal command without handling it twice" do
    key = SecureRandom.uuid
    params = { client_idempotency_key: key, chat_message: { text: "/goal plan launch" } }

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: params
    }.to change(ChatGoal, :count).by(1)
    first_body = response.parsed_body

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: params
    }.not_to change(ChatGoal, :count)

    expect(response.parsed_body).to eq(first_body)
  end

  it "carries a queued send key onto its later promoted message" do
    chat.update!(turn_in_flight: true)
    key = SecureRandom.uuid

    post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { client_idempotency_key: key, chat_message: { text: "After this turn" } }

    expect(response).to have_http_status(:ok)
    queued = chat.chat_queued_messages.find_by!(client_idempotency_key: key)
    first_body = response.parsed_body
    expect {
      post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { client_idempotency_key: key, chat_message: { text: "After this turn" } }
    }.not_to change(ChatQueuedMessage, :count)
    expect(response.parsed_body).to eq(first_body)

    chat.update!(turn_in_flight: false)
    expect(ChatQueuedMessagePromoter.deliver_one_if_idle!(chat)).to be(true)
    message = chat.messages.find_by!(client_idempotency_key: key)
    expect(message.content.fetch("text")).to eq("After this turn")
    expect(queued.reload.delivered_at).to be_present
    expect(ChatIngressReceipt.find_by!(idempotency_key: key).chat_message).to eq(message)
  end
end
