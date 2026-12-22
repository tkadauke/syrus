require "rails_helper"

RSpec.describe DatabaseConnectionLoss do
  def mysql_error(number, message = "driver message")
    Mysql2::Error.new(message, nil, number)
  end

  def wrapped(cause, message = "wrapped")
    raise cause
  rescue StandardError
    begin
      raise ActiveRecord::StatementInvalid, message
    rescue ActiveRecord::StatementInvalid => e
      e
    end
  end

  describe ".lost_exception? / .unreachable?" do
    [ 2006, 2013 ].each do |number|
      it "reads vendor error #{number} from a wrapped Mysql2::Error" do
        error = wrapped(mysql_error(number))

        expect(described_class.lost_exception?(error)).to be(true)
        expect(described_class.unreachable?(error)).to be(true)
      end
    end

    it "is not fooled by lost-connection text on an exception with another error number" do
      error = wrapped(mysql_error(1062, "Lost connection to MySQL server; MySQL server has gone away"),
                      "Lost connection to MySQL server")

      expect(described_class.lost_exception?(error)).to be(false)
      expect(described_class.unreachable?(error)).to be(false)
    end

    it "is not fooled by lost-connection text without a vendor error" do
      error = ActiveRecord::StatementInvalid.new("Mysql2::Error: MySQL server has gone away")

      expect(described_class.lost_exception?(error)).to be(false)
    end

    it "still recognises ActiveRecord::ConnectionFailed by class" do
      expect(described_class.lost_exception?(ActiveRecord::ConnectionFailed.new("x"))).to be(true)
    end

    it "treats pool exhaustion as neither lost nor unreachable" do
      error = ActiveRecord::ConnectionTimeoutError.new("pool")

      expect(described_class.unreachable?(error)).to be(false)
    end
  end

  describe ".lost?" do
    it "reads the class or the recorded vendor number, never a message" do
      expect(described_class.lost?("ActiveRecord::ConnectionFailed")).to be(true)
      expect(described_class.lost?("ActiveRecord::StatementInvalid", 2013)).to be(true)
      expect(described_class.lost?("ActiveRecord::StatementInvalid", 1213)).to be(false)
      expect(described_class.lost?("ActiveRecord::StatementInvalid")).to be(false)
    end
  end

  describe ".error_number_for" do
    it "finds the number on the cause chain" do
      expect(described_class.error_number_for(wrapped(mysql_error(2006)))).to eq(2006)
      expect(described_class.error_number_for(RuntimeError.new("x"))).to be_nil
    end
  end
end
