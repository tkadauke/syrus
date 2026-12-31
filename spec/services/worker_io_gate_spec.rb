require "rails_helper"

RSpec.describe WorkerIoGate do
  include FlockContentionHelper

  it "serializes archive IO within a worker data root" do
    Dir.mktmpdir do |root|
      stub_const("ENV", ENV.to_h.merge("SYRUS_DATA_ROOT" => root))
      expect_serialized_flock(-> { described_class.synchronize { :prepared } }) do |contend|
        described_class.synchronize { contend.call }
      end
    end
  end
end
