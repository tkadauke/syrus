require "rails_helper"

# The fixture exhausts five RuntimeSession states and three optional operation
# and input-lease identities on either side of ResultFence#settle.
RSpec.describe "RuntimeResultFence model conformance" do
  cases = FormalConformance.cases("runtime_result_fence")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:session) do
    RuntimeSession.create!(repository:, chat_session:, workspace_ref: "runtime", provider_key: "stub",
                           display_name: "Runtime", state: "running", primary: true)
  end

  it "covers every modeled state, operation identity, and lease identity" do
    identities = [ nil, 0, 1 ]
    expect_input_coverage(cases, opened_operation: identities, current_operation: identities,
      opened_lease: identities, current_lease: identities, state: %w[starting running failed stopping stopped])
  end

  cases.each do |example|
    opened, current, opened_lease, current_lease, state = example.values_at(
      "opened_operation", "current_operation", "opened_lease", "current_lease", "state"
    )

    it "settles operations #{opened.inspect}/#{current.inspect}, leases #{opened_lease.inspect}/#{current_lease.inspect}, state #{state}" do
      session.update!(metadata: { "runtime_operation" => opened.nil? ? nil : { "id" => opened.to_s } }.compact)
      lease = if opened_lease
        RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "model fixture")
      end
      fence = RuntimeSessions::ResultFence.open(session, lease_mode: "input")

      unless current_lease == opened_lease
        lease&.release!
        RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "model takeover") if current_lease
      end
      session.update!(state:, metadata: { "runtime_operation" => current.nil? ? nil : { "id" => current.to_s } }.compact)

      verdict = fence.settle("inspect")
      logs = RuntimeSessions::Operation.logs(session.reload)

      expect(verdict.usable?).to eq(example.fetch("usable"))
      expect(verdict.reason).to eq(example["reason"])
      expect(verdict.lease_id.present?).to eq(current_lease.present?)
      expect(!verdict.usable?).to eq(example.fetch("diagnostic"))
      expect(logs.any? { |log| log["message"].include?(verdict.reason.to_s) }).to eq(example.fetch("logged"))
    end
  end
end
