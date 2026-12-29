RSpec.shared_context "responsive PostgreSQL connection" do
  let(:observation) { { "epoch" => "123456", "replica" => "t", "replay_epoch" => "123450" } }

  before do
    allow(client).to receive(:setnonblocking).with(true)
    allow(client).to receive(:flush).and_return(true)
    allow(client).to receive(:block).with(be > 0).and_return(true)
    command = double("command", check: true, clear: nil, first: observation)
    pending = false
    allow(client).to receive(:sync_get_result) do
      pending = !pending
      command if pending
    end
  end
end
