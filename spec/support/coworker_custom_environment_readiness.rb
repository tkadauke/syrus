require_relative "spec_world"

# Feature behavior specs construct the gate directly and should not depend on
# the machine running the suite having a production registry or worker fleet.
# Readiness specs override this default with the prerequisite under test.
SpecWorld.part(:coworker_custom_environment_readiness) do
  allow(Features::CoworkerCustomEnvironmentsReadiness).to receive(:call).and_return(
    healthy: true,
    checks: []
  )
end
