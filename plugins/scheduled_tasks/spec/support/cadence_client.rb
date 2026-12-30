module ScheduledTasksCadenceClient
  def stub_cadence_client(&response)
    client = Object.new
    client.define_singleton_method(:generate_text) { |**request| response.call(**request) }
    allow(ScheduledTasks::Schedules::CadenceLlmFallback).to receive(:client_factory).and_return(->(_user) { client })
  end
end
