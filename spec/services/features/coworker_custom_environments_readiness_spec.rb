require "rails_helper"

RSpec.describe Features::CoworkerCustomEnvironmentsReadiness do
  subject(:readiness) { described_class.new }

  let(:healthy_check) { described_class::Check.new(key: "ok", healthy: true, message: "ready") }

  before do
    %i[plugins registry namespaces builder egress scanner standard_base worker queues retention].each do |name|
      allow(readiness).to receive(name).and_return(healthy_check)
    end
  end

  it "is healthy only when every deployment and worker prerequisite is healthy" do
    expect(readiness.call).to include(healthy: true)

    allow(readiness).to receive(:scanner).and_return(
      described_class::Check.new(key: "scanner", healthy: false, message: "refresh scanners")
    )

    expect(readiness.call).to include(
      healthy: false,
      checks: include(hash_including(key: "scanner", healthy: false, message: "refresh scanners"))
    )
  end

  it "fails closed when a probe raises" do
    allow(readiness).to receive(:worker).and_raise(ActiveRecord::StatementInvalid, "rolling deploy")

    expect(readiness.call).to eq(
      healthy: false,
      checks: [ { key: "readiness", healthy: false, message: "Readiness could not be determined." } ]
    )
  end
end
