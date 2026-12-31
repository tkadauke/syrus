module ScheduledTasksCadenceClient
  def stub_cadence_preview(user:, input:, intent:)
    response = { candidates: [ { content: { parts: [ { text: intent.to_json } ] } } ] }
    stub_request(:post, %r{https://generativelanguage\.googleapis\.com/.+:generateContent})
      .with(headers: { "x-goog-api-key" => user.gemini_api_key }) do |request|
        JSON.parse(request.body).fetch("contents").any? do |content|
          content.fetch("parts").any? { |part| part["text"]&.include?(input) }
        end
      end.to_return(status: 200, body: response.to_json)
  end

  def stub_cadence_client(&response)
    client = Object.new
    client.define_singleton_method(:generate_text) { |**request| response.call(**request) }
    allow(ScheduledTasks::Schedules::CadenceLlmFallback).to receive(:client_factory).and_return(->(_user) { client })
  end
end
