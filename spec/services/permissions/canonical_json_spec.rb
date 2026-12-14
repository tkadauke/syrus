require "rails_helper"

RSpec.describe Permissions::CanonicalJson do
  describe ".value" do
    it "recursively sorts and stringifies JSON object keys and symbols" do
      value = {
        z: [ { beta: :allowed, "alpha" => 1 } ],
        "a" => { nested: :value }
      }

      expect(described_class.value(value)).to eq(
        "a" => { "nested" => "value" },
        "z" => [ { "alpha" => 1, "beta" => "allowed" } ]
      )
    end

    it "leaves JSON scalar values unchanged" do
      expect(described_class.value([ nil, true, false, 3, "text" ])).to eq([ nil, true, false, 3, "text" ])
    end
  end
end
