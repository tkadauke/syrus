require "rails_helper"
require_relative "../../support/repair_evidence_hold_conformance"

RSpec.describe "EvidenceHold model conformance: main branch repair auto-approval, part 3 of 6", type: :request do
  include_context "main branch repair rule approval"

  include_examples "evidence hold conformance", MainBranchRepairEvidenceHoldReplay.cases, full_fixture: false, part: 3, of: 6
end
