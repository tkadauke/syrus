RSpec.configure do |config|
  # Feature behavior specs construct the gate directly and should not depend on
  # the machine running the suite having a production registry or worker fleet.
  # Readiness specs override this default with the prerequisite under test.
  config.before do
    allow(Features::CoworkerCustomEnvironmentsReadiness).to receive(:call).and_return(
      healthy: true,
      checks: []
    )
  end
end
