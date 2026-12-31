require "rails_helper"

RSpec.describe Api::V1::Admin::BaseController do
  describe "boolean query parameters" do
    def parity_payload(value)
      controller = Api::V1::Admin::PermissionParityController.new
      controller.request = ActionDispatch::TestRequest.create
      controller.set_response!(ActionDispatch::TestResponse.new)
      controller.params = { summary: value }.compact
      controller.show
      controller.response.parsed_body
    end

    it "accepts the canonical case-insensitive truthy query values" do
      [ "true", "TRUE", "1", 1, "yes", "YES" ].each do |value|
        expect(parity_payload(value)).to include("policies"), "Missing summary for #{value.inspect}"
      end
    end

    it "rejects other and missing query values" do
      [ "false", "0", "no", "on", "", nil ].each do |value|
        payload = parity_payload(value)
        expect(payload).to include("events")
        expect(payload).not_to include("policies"), "Unexpected summary for #{value.inspect}"
      end
    end
  end
end
