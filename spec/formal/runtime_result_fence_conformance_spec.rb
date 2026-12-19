require "rails_helper"

# The fixture exhausts five RuntimeSession states and three optional operation
# identities on either side of ResultFence#settle. The operation id names the
# generation and its recorded lease; a takeover creates a different operation.
RSpec.describe "RuntimeResultFence model conformance" do
  cases = FormalConformance.cases("runtime_result_fence")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:session) do
    RuntimeSession.create!(repository:, chat_session:, workspace_ref: "runtime", provider_key: "stub",
                           display_name: "Runtime", state: "running", primary: true)
  end

  it "covers every modeled state and operation identity" do
    expect(cases.size).to eq(45)
  end

  cases.each do |example|
    opened, current, state = example.values_at("opened_operation", "current_operation", "state")

    it "settles opened #{opened.inspect}, current #{current.inspect}, state #{state}" do
      session.update!(state:, metadata: { "runtime_operation" => opened.nil? ? nil : { "id" => opened.to_s } }.compact)
      fence = RuntimeSessions::ResultFence.open(session)
      session.update!(metadata: { "runtime_operation" => current.nil? ? nil : { "id" => current.to_s } }.compact)

      verdict = fence.settle("inspect")
      logs = RuntimeSessions::Operation.logs(session.reload)

      expect(verdict.usable?).to eq(example.fetch("usable"))
      expect(verdict.reason).to eq(example["reason"])
      expect(!verdict.usable?).to eq(example.fetch("diagnostic"))
      expect(logs.any? { |log| log["message"].include?(verdict.reason.to_s) }).to eq(example.fetch("logged"))
    end
  end
end
